import Foundation
import AppKit
import ApplicationServices

// ============================================================================
// MARK: - 协调器：接入 AppWatcher 后台扫描周期（零阻塞 / 防死循环）
// ============================================================================

final class SwarmAutoResumeCoordinator {
    private let scanner = SwarmBoardScanner()
    private let lock = NSLock()

    private var lastBoardScanAt: Date = .distantPast
    private var lastSidebarScrollAt: Date = .distantPast
    private var stoppedFirstSeen: [String: Date] = [:]
    private var resumeHistory: [String: (count: Int, lastAt: Date)] = [:]
    private var wakeHistory: [String: (count: Int, lastAt: Date)] = [:]
    private var recentBoardWakes: [String: [Date]] = [:]
    private var respawnHistory: [String: (count: Int, lastAt: Date)] = [:]
    private var recentBoardRespawns: [String: [Date]] = [:]
    private var spawnedNamesByBoard: [String: Set<String>] = [:]
    private var poisonedConversationIds = Set<String>()
    private var poisonedTitleKeys = Set<String>()
    private var poisonedHandoverAttempted = Set<String>()
    private var waitHumanNotified: [String: Date] = [:]
    private var limitReachedNotified = Set<String>()
    private var blueDotInspected: [String: (fingerprint: String, action: SwarmResumeAction, checkedAt: Date)] = [:]
    private var inFlightTaskKey: String? = nil

    // 手动触发「立即巡检」标志（可绕过 scanInterval、stoppedGrace 与滚动冷却）
    private var forceScanRequested: Bool = false
    private var lastYieldedToSupervisor: Bool = false

    var hasForcedScanPending: Bool {
        lock.lock()
        defer { lock.unlock() }
        return forceScanRequested
    }

    func requestImmediateScan() {
        lock.lock()
        forceScanRequested = true
        lastBoardScanAt = .distantPast
        lastSidebarScrollAt = .distantPast
        lock.unlock()
    }

    func resetLimits() {
        lock.lock()
        resumeHistory.removeAll()
        wakeHistory.removeAll()
        recentBoardWakes.removeAll()
        respawnHistory.removeAll()
        recentBoardRespawns.removeAll()
        spawnedNamesByBoard.removeAll()
        poisonedConversationIds.removeAll()
        poisonedTitleKeys.removeAll()
        poisonedHandoverAttempted.removeAll()
        waitHumanNotified.removeAll()
        limitReachedNotified.removeAll()
        stoppedFirstSeen.removeAll()
        blueDotInspected.removeAll()
        lastSidebarScrollAt = .distantPast
        lock.unlock()
    }

    private func markPoisoned(conversationId: String, title: String) {
        let tKey = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        poisonedConversationIds.insert(conversationId)
        if !tKey.isEmpty { poisonedTitleKeys.insert(tKey) }
        lock.unlock()
    }

    func isPoisoned(conversationId: String, title: String) -> Bool {
        let tKey = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        lock.lock()
        defer { lock.unlock() }
        return poisonedConversationIds.contains(conversationId) || (!tKey.isEmpty && poisonedTitleKeys.contains(tKey))
    }

    /// 计算该看板下一个全局唯一的新 Worker 名称（如 设置中心终版重构-w5），彻底杜绝与侧边栏旧会话重名冲突
    func nextFreshWorkerName(for board: SwarmBoardSnapshot, sidebarEntries: [DeepSidebarEntry]) -> String {
        let prefix = "\(board.swarmName)-w"
        let prefixLow = prefix.lowercased()
        var maxIdx = 0

        func scanName(_ raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let low = trimmed.lowercased()
            guard low.hasPrefix(prefixLow) else { return }
            let suffix = String(low.dropFirst(prefixLow.count))
            if let num = Int(suffix), num > maxIdx {
                maxIdx = num
            }
        }

        for n in board.knownWorkerNames { scanName(n) }
        for e in sidebarEntries { scanName(e.info.title) }
        lock.lock()
        let prevSpawned = spawnedNamesByBoard[board.boardFile] ?? []
        lock.unlock()
        for n in prevSpawned { scanName(n) }

        return "\(prefix)\(maxIdx + 1)"
    }

    /// 由 AppWatcher 在每次常规扫描尾声调用（仅在无红旗活跃、用户空闲时执行，绝不阻塞 scanQueue）
    /// 三级优先级：1) Swarm in_progress 断流续跑 -> 2) 新解锁 RUNNABLE 自动换新干净窗口（或降级唤醒年轻会话） -> 3) 蓝点（准备就绪）逐一核查清理与普通蓝点中断续跑
    func tick(
        config: Config,
        app: NSRunningApplication,
        allSidebarEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        isUserInteracting: @autoclosure () -> Bool,
        currentOpenId: String?,
        currentOpenTitle: String?,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        runOnScanQueue: @escaping (@escaping () -> Void) -> Void,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        let cfg = config.swarmAutoResume
        let now = Date()
        lock.lock()
        let forced = forceScanRequested
        let busy = (inFlightTaskKey != nil)
        let sinceLast = now.timeIntervalSince(lastBoardScanAt)
        let sinceScroll = now.timeIntervalSince(lastSidebarScrollAt)
        if !forced && (!cfg.isEnabled || busy || sinceLast < cfg.scanIntervalSec) {
            lock.unlock()
            return
        }
        if busy {
            lock.unlock()
            return
        }
        lock.unlock()

        // 当外部 swarm-dashboard AI Supervisor 在线值守（或正在批量开窗）时，内置巡检自动让权避免双头重复发消息/开窗；一旦外部停止则秒级无缝兜底接管
        if !forced {
            if SwarmLauncherLock.isActive() { return }
            if ExternalSupervisorLease.isActive() {
                lock.lock()
                let shouldLog = !lastYieldedToSupervisor
                lastYieldedToSupervisor = true
                lock.unlock()
                if shouldLog {
                    Logger.log("SWARM", "检测到外部 Swarm Dashboard AI Supervisor 已接管编排，内置自动续跑暂时让权（仅保留审批守护与 AX Bridge）。")
                }
                return
            } else {
                lock.lock()
                let wasYielded = lastYieldedToSupervisor
                lastYieldedToSupervisor = false
                lock.unlock()
                if wasYielded {
                    Logger.log("SWARM", BrandDefaults.externalSupervisorTakeoverBackLogMessage)
                }
            }
        }

        // 在非强制模式下，确认用户空闲超过 idleBeforeResumeSec，避免打扰人工操作（此时不消耗 lastBoardScanAt，空闲后立刻可扫！）
        let userInteractingNow = !forced ? isUserInteracting() : false
        if !forced {
            if userInteractingNow { return }
            let idleSec = AXHelper.secondsSinceLastUserInput()
            if app.isActive && idleSec < cfg.idleBeforeResumeSec { return }
        }

        lock.lock()
        forceScanRequested = false
        lastBoardScanAt = now
        lock.unlock()

        let boards = scanner.scanBoards(extraRoots: cfg.swarm_board_roots ?? [])
        let activeTasks = boards.flatMap { $0.inProgressTasks }

        // 清理已经不在 in_progress 列表里的陈旧追踪键
        let activeKeys = Set(activeTasks.map { $0.trackingKey })
        lock.lock()
        stoppedFirstSeen = stoppedFirstSeen.filter { activeKeys.contains($0.key) }
        waitHumanNotified = waitHumanNotified.filter { activeKeys.contains($0.key) }
        limitReachedNotified = limitReachedNotified.intersection(activeKeys)
        lock.unlock()

        // 封装统一的三级分发器（严格按侧边栏自上而下顺序，命中顶部候选则完全不滚屏）
        func tryDispatch(entries: [DeepSidebarEntry], scrollBar: AXUIElement?) -> Bool {
            // 优先级 1：看板 in_progress 但侧边栏已停的 Swarm Worker 断点续跑
            if let target = selectInProgressTarget(
                activeTasks: activeTasks,
                entries: entries,
                config: config,
                cfg: cfg,
                now: now,
                forced: forced,
                onEvent: onEvent
            ) {
                handleInProgressTarget(
                    target: target,
                    scrollBar: scrollBar,
                    config: config,
                    cfg: cfg,
                    windowTitles: windowTitles,
                    candidateWindows: candidateWindows,
                    currentOpenId: currentOpenId,
                    currentOpenTitle: currentOpenTitle,
                    forced: forced,
                    isCancelled: isCancelled,
                    windowsProvider: windowsProvider,
                    isUserInteractingProvider: isUserInteractingProvider,
                    findLiveSidebarButton: findLiveSidebarButton,
                    runOnScanQueue: runOnScanQueue,
                    onEvent: onEvent,
                    onScheduleReturn: onScheduleReturn
                )
                return true
            }

            // 优先级 2A（默认开启）：已开跑看板有新解锁 RUNNABLE 任务 -> 直接换新干净窗口接力（绝不复用老长会话，根治 POLICY_DECISION_DENY）
            if cfg.isRespawnFreshWindowEnabled,
               let boardToRespawn = selectBoardForFreshRespawn(
                   boards: boards,
                   cfg: cfg,
                   now: now,
                   forced: forced,
                   isUserInteracting: userInteractingNow
               ) {
                handleFreshWindowRespawn(
                    board: boardToRespawn,
                    sidebarEntries: entries,
                    config: config,
                    cfg: cfg,
                    currentOpenId: currentOpenId,
                    currentOpenTitle: currentOpenTitle,
                    isCancelled: isCancelled,
                    onEvent: onEvent,
                    onScheduleReturn: onScheduleReturn
                )
                return true
            }

            // 优先级 2B（降级选项）：仅当关闭「换新窗口」且开启「唤醒老会话」时，才唤醒干满 < maxTasksPerSession 的年轻空闲 Worker
            if !cfg.isRespawnFreshWindowEnabled && cfg.isWakeIdleSwarmWorkersEnabled,
               let wakeup = selectTopIdleWakeupTarget(
                   boards: boards,
                   in: entries,
                   config: config,
                   cfg: cfg,
                   now: now,
                   forced: forced
               ) {
                handleIdleWakeupTarget(
                    board: wakeup.board,
                    entry: wakeup.entry,
                    scrollBar: scrollBar,
                    config: config,
                    cfg: cfg,
                    windowTitles: windowTitles,
                    candidateWindows: candidateWindows,
                    currentOpenId: currentOpenId,
                    currentOpenTitle: currentOpenTitle,
                    forced: forced,
                    isCancelled: isCancelled,
                    windowsProvider: windowsProvider,
                    isUserInteractingProvider: isUserInteractingProvider,
                    findLiveSidebarButton: findLiveSidebarButton,
                    onEvent: onEvent,
                    onScheduleReturn: onScheduleReturn
                )
                return true
            }

            // 优先级 3：蓝点（准备就绪）逐一核查与清理（自上而下；Swarm 已完工蓝点做策略封禁体检并清点，普通蓝点做严格中断研判）
            if cfg.isBlueDotGeneralChatsEnabled,
               let blueTarget = selectNextBlueDotTarget(
                   entries: entries,
                   boards: boards,
                   config: config,
                   cfg: cfg,
                   now: now,
                   forced: forced
               ) {
                if blueTarget.isSwarmWorker {
                    handleFinishedSwarmBlueDotCheck(
                        entry: blueTarget.entry,
                        scrollBar: scrollBar,
                        config: config,
                        windowTitles: windowTitles,
                        candidateWindows: candidateWindows,
                        currentOpenId: currentOpenId,
                        currentOpenTitle: currentOpenTitle,
                        isCancelled: isCancelled,
                        windowsProvider: windowsProvider,
                        findLiveSidebarButton: findLiveSidebarButton,
                        onEvent: onEvent,
                        onScheduleReturn: onScheduleReturn
                    )
                } else {
                    handleGeneralBlueDotTarget(
                        entry: blueTarget.entry,
                        scrollBar: scrollBar,
                        config: config,
                        cfg: cfg,
                        windowTitles: windowTitles,
                        candidateWindows: candidateWindows,
                        currentOpenId: currentOpenId,
                        currentOpenTitle: currentOpenTitle,
                        forced: forced,
                        isCancelled: isCancelled,
                        windowsProvider: windowsProvider,
                        isUserInteractingProvider: isUserInteractingProvider,
                        findLiveSidebarButton: findLiveSidebarButton,
                        runOnScanQueue: runOnScanQueue,
                        onEvent: onEvent,
                        onScheduleReturn: onScheduleReturn
                    )
                }
                return true
            }

            return false
        }

        // 第一步：开始新一轮审查前，若侧边栏不在最顶部（且开启了自动滚动且用户空闲），先归顶到 0.0 从最上方最新会话看起
        let checkInteracting: () -> Bool = {
            if forced { return false }
            let wins = windowsProvider()
            return isUserInteractingProvider(wins)
        }
        let topScan = SwarmSidebarScanner.collectAllEntries(
            in: candidateWindows,
            fallbackEntries: allSidebarEntries,
            allowScroll: false,
            ensureStartAtTop: false,
            allowProgrammaticScroll: false,
            isCancelled: isCancelled,
            isUserInteracting: checkInteracting
        )
        if tryDispatch(entries: topScan.entries, scrollBar: topScan.scrollBar) {
            return
        }

        // 第二步：仅在真正存在「缺失未找到的活跃/待唤醒 Worker」或「零滚动结果尚未越过蓝点区」时才驱动侧边栏向下滚动；
        // 避免已有未启动看板（如 knownWorkers=0）或全员忙碌时每 15 秒无意义上下空滚！
        let missingInProgressWorker = activeTasks.contains { task in
            matchDeepSidebarEntry(for: task.assignee, in: topScan.entries) == nil
        }
        let missingIdleWorkerForRunnableBoard = cfg.isWakeIdleSwarmWorkersEnabled && boards.contains { board in
            guard !board.runnableTasks.isEmpty else { return false }
            let busySet = Set(board.inProgressTasks.map { $0.assignee.lowercased() })
            let idleKnownWorkers = board.knownWorkerNames.filter { !busySet.contains($0.lowercased()) }
            guard !idleKnownWorkers.isEmpty else { return false }
            return idleKnownWorkers.contains { workerName in
                matchDeepSidebarEntry(for: workerName, in: topScan.entries) == nil
            }
        }
        let topAlreadyPassedBlueZone: Bool = {
            guard topScan.entries.count >= 8 else { return false }
            let tail = topScan.entries.suffix(6)
            return !tail.contains { $0.info.isReady || $0.info.isInProgress || $0.info.isFlagged }
        }()
        let needScrollForMissingWorker = (missingInProgressWorker || missingIdleWorkerForRunnableBoard) && (forced || sinceScroll >= 60.0)
        let needScrollForBlueDots = cfg.isBlueDotGeneralChatsEnabled && !topAlreadyPassedBlueZone && (forced || sinceScroll >= 120.0)
        let shouldAutoScroll = cfg.isAutoScrollSidebarEnabled && !isCancelled() && !checkInteracting() && (
            needScrollForMissingWorker || needScrollForBlueDots
        )

        var latestEntries = topScan.entries
        if shouldAutoScroll {
            lock.lock()
            lastSidebarScrollAt = now
            lock.unlock()
            let scrolledScan = SwarmSidebarScanner.collectAllEntries(
                in: candidateWindows,
                fallbackEntries: allSidebarEntries,
                allowScroll: true,
                ensureStartAtTop: false,
                allowProgrammaticScroll: cfg.isAutoScrollSidebarEnabled,
                isCancelled: isCancelled,
                isUserInteracting: checkInteracting
            )
            latestEntries = scrolledScan.entries
            let blueCount = scrolledScan.entries.filter { $0.info.isReady }.count
            let stopDesc = scrolledScan.stoppedEarlyAt.map { String(format: "%.0f%% 处无蓝点早停", $0 * 100) } ?? "扫完"
            Logger.log("SWARM", "自顶向下温和滚扫完成（\(stopDesc)）：共扫描 \(scrolledScan.entries.count) 个会话，蓝点 \(blueCount) 个。")
            if tryDispatch(entries: scrolledScan.entries, scrollBar: scrolledScan.scrollBar) {
                return
            }
        }

        if forced {
            var taskStates: [String] = []
            for t in activeTasks {
                if let e = matchDeepSidebarEntry(for: t.assignee, in: latestEntries) {
                    let st = e.info.isInProgress ? "在跑" : (e.info.isFlagged ? "红旗" : (isPoisoned(conversationId: e.info.id, title: e.info.title) ? "已封禁拉黑" : "已停/冷却中"))
                    taskStates.append("\(t.assignee)#\(t.taskId)=\(st)")
                } else {
                    taskStates.append("\(t.assignee)#\(t.taskId)=未见侧边栏")
                }
            }
            let blueCount = latestEntries.filter { $0.info.isReady }.count
            Logger.log("SWARM", "手动巡检完成：无可立即动作项（in_progress=\(activeTasks.count)，蓝点=\(blueCount)，已扫会话=\(latestEntries.count)）| 明细: \(taskStates.joined(separator: ", "))")
            onEvent("SWARM_INFO", "巡检完成：\(activeTasks.count) 路在跑，蓝点 \(blueCount)", nil)
        }
    }

    // MARK: - 优先级 1：Swarm in_progress 续跑

    private func selectInProgressTarget(
        activeTasks: [SwarmInProgressTask],
        entries: [DeepSidebarEntry],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void
    ) -> (task: SwarmInProgressTask, entry: DeepSidebarEntry)? {
        for task in activeTasks {
            guard let entry = matchDeepSidebarEntry(for: task.assignee, in: entries) else {
                continue
            }
            if config.isConversationExcluded(id: entry.info.id, title: entry.info.title) { continue }
            if isPoisoned(conversationId: entry.info.id, title: entry.info.title) { continue }
            if entry.info.isInProgress || entry.info.isFlagged {
                lock.lock()
                stoppedFirstSeen.removeValue(forKey: task.trackingKey)
                lock.unlock()
                continue
            }

            lock.lock()
            let firstSeen = stoppedFirstSeen[task.trackingKey] ?? {
                stoppedFirstSeen[task.trackingKey] = now
                return now
            }()
            let hist = resumeHistory[task.trackingKey]
            let prevWaitHuman = waitHumanNotified[task.trackingKey]
            let limitAlerted = limitReachedNotified.contains(task.trackingKey)
            lock.unlock()

            if !forced && now.timeIntervalSince(firstSeen) < cfg.stoppedGraceSec {
                continue
            }
            if !forced, let whAt = prevWaitHuman, now.timeIntervalSince(whAt) < 600.0 {
                continue
            }
            if let h = hist, h.count >= cfg.maxResumesPerTask {
                if !limitAlerted {
                    lock.lock()
                    limitReachedNotified.insert(task.trackingKey)
                    lock.unlock()
                    let msg = "Swarm 任务 #\(task.taskId)「\(task.assignee)」已自动续跑 \(h.count) 次仍中断，已熔断停手，请人工检查"
                    Logger.log("SWARM-LIMIT", msg)
                    let review = PendingReviewItem(
                        key: "swarm_limit:\(task.trackingKey)",
                        timestamp: now,
                        conversationId: entry.info.id,
                        conversationTitle: entry.info.title,
                        toolName: "Swarm 续跑熔断",
                        tier: "SWARM-Limit",
                        reason: msg,
                        isErrorAlert: true
                    )
                    onEvent("ALERT", "Swarm 达上限: \(task.assignee)", review)
                }
                continue
            }
            if !forced, let h = hist, now.timeIntervalSince(h.lastAt) < cfg.cooldownPerTaskSec {
                continue
            }
            return (task, entry)
        }
        return nil
    }

    private func handleInProgressTarget(
        target: (task: SwarmInProgressTask, entry: DeepSidebarEntry),
        scrollBar: AXUIElement?,
        config: Config,
        cfg: SwarmAutoResumeConfig,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        forced: Bool,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        runOnScanQueue: @escaping (@escaping () -> Void) -> Void,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        lock.lock()
        inFlightTaskKey = target.task.trackingKey
        lock.unlock()

        let alreadyOpen = target.entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: target.entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                target.entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-WARN", "后台切至中断会话「\(target.entry.info.title)」失败")
                releaseInFlight()
                return
            }
            usleep(550_000)
        }

        let liveWinsNow = windowsProvider()
        let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWinsNow.isEmpty ? candidateWindows : liveWinsNow)
        if chatSnap.isStreaming {
            Logger.log("SWARM", "切入「\(target.entry.info.title)」后确认仍在流式输出中，跳过。")
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: target.entry.info.id, onScheduleReturn: onScheduleReturn)
            releaseInFlight()
            return
        }

        let finishVerdict: (SwarmJudgeVerdict) -> Void = { [weak self] verdict in
            guard let self = self else { return }
            defer { self.releaseInFlight() }
            guard !isCancelled() else { return }

            Logger.log("SWARM-JUDGE", "[\(verdict.source)] \(target.task.assignee) #\(target.task.taskId) -> \(verdict.action.rawValue) | 原因: \(verdict.reason)")

            switch verdict.action {
            case .continue:
                let liveWindows = windowsProvider()
                guard !liveWindows.isEmpty else {
                    Logger.log("SWARM-WARN", "续跑发送前未发现可用窗口，本轮放弃")
                    return
                }
                if !forced && isUserInteractingProvider(liveWindows) {
                    Logger.log("SWARM", "检测到用户正在操作目标应用，推迟「\(target.task.assignee)」自动续跑")
                    return
                }
                let liveTitles = liveWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
                let stillOnTarget = AXHelper.windowTitleMatchesConversation(convTitle: target.entry.info.title, windowTitles: liveTitles)
                if !stillOnTarget {
                    let ok = SwarmSidebarScanner.activateEntry(target.entry, scrollBar: scrollBar, windowsProvider: windowsProvider, findLiveSidebarButton: findLiveSidebarButton)
                    if !ok {
                        Logger.log("SWARM-WARN", "续跑发送前重切「\(target.entry.info.title)」失败，本轮放弃")
                        return
                    }
                    usleep(450_000)
                }
                guard !isCancelled() else { return }
                let res = SwarmChatInspector.sendBackgroundReply(
                    text: verdict.reply,
                    in: liveWindows,
                    dryRun: config.dryRun,
                    isCancelled: isCancelled
                )
                if res.sent {
                    self.lock.lock()
                    let prevCount = self.resumeHistory[target.task.trackingKey]?.count ?? 0
                    self.resumeHistory[target.task.trackingKey] = (prevCount + 1, Date())
                    self.stoppedFirstSeen.removeValue(forKey: target.task.trackingKey)
                    self.lock.unlock()
                    Logger.log("SWARM-RESUME", "✅ \(target.task.assignee) (#\(target.task.taskId)) 第 \(prevCount + 1)/\(cfg.maxResumesPerTask) 次续跑成功: \(res.note) | \(verdict.reason)")
                    onEvent("SWARM_RESUMED", "续跑 \(target.task.assignee) #\(target.task.taskId)（\(verdict.source)）", nil)
                } else {
                    Logger.log("SWARM-WARN", "⚠️ \(target.task.assignee) (#\(target.task.taskId)) 续跑发送未完成: \(res.note)")
                }

            case .waitHuman:
                let handoffPrompt: String? = (verdict.source == "poisoned_guard")
                    ? SwarmResumeJudge.buildCleanWindowHandoffPrompt(
                        title: target.entry.info.title,
                        reply: chatSnap.lastAssistantReply,
                        task: target.task
                    )
                    : nil
                if verdict.source == "poisoned_guard" {
                    self.markPoisoned(conversationId: target.entry.info.id, title: target.entry.info.title)
                    Logger.log("SWARM-POISON", "🚫 永久拉黑被策略封禁的旧会话「\(target.entry.info.title)」(\(target.entry.info.id))，不再尝试续跑。")

                    self.lock.lock()
                    let alreadyHanded = self.poisonedHandoverAttempted.contains(target.task.trackingKey)
                    if !alreadyHanded && cfg.isRespawnFreshWindowEnabled && !target.task.projectPath.isEmpty {
                        self.poisonedHandoverAttempted.insert(target.task.trackingKey)
                    }
                    self.lock.unlock()

                    let idleNow = AXHelper.secondsSinceLastUserInput()
                    let canAutoSpawn = !alreadyHanded && cfg.isRespawnFreshWindowEnabled && !target.task.projectPath.isEmpty && (forced || idleNow >= cfg.idleBeforeRespawnSec)
                    if canAutoSpawn {
                        let extracted = SwarmResumeJudge.extractStructuredHandoff(from: chatSnap.lastAssistantReply)
                        let focusBrief = extracted?.summary ?? "【检查点接力】原窗口 \(target.task.assignee) 触发 POLICY_DECISION_DENY 策略误拦，请核验 #\(target.task.taskId) 已有进度并完成剩余验证与结单。"
                        Logger.log("SWARM-RESPAWN", "🚀 策略拦截自动交接：为 #\(target.task.taskId) 释放旧锁并开启干净新窗携带交接上下文续接...")
                        CleanWindowHandoffLauncher.launchSwarmHandover(
                            boardProject: target.task.projectPath,
                            swarmName: target.task.swarmName,
                            workerName: nil,
                            taskId: target.task.taskId,
                            focus: focusBrief,
                            releaseHandover: true,
                            dryRun: config.dryRun
                        ) { ok, note in
                            if ok {
                                Logger.log("SWARM-RESPAWN", "✅ 策略拦截自动换干净新窗成功 (#\(target.task.taskId)): \(note)")
                                onEvent("SWARM_RESPAWNED", "策略拦截自动换新窗接力 #\(target.task.taskId)", nil)
                            } else {
                                Logger.log("SWARM-WARN", "⚠️ 策略拦截自动换新窗失败 (#\(target.task.taskId)): \(note)")
                                let fallbackReview = PendingReviewItem(
                                    key: "swarm_wait:\(target.task.trackingKey)",
                                    timestamp: Date(),
                                    conversationId: target.entry.info.id,
                                    conversationTitle: target.entry.info.title,
                                    toolName: "策略封禁(已提取交接)",
                                    tier: "SWARM-Poisoned",
                                    reason: "自动换新窗失败(\(AXHelper.normalizeText(note, maxLength: 60)))，可一键开新窗或复制交接提示词",
                                    isErrorAlert: true,
                                    handoffPrompt: handoffPrompt,
                                    handoffProjectPath: target.task.projectPath
                                )
                                onEvent("ALERT", "旧会话被封禁(待一键接力): \(target.task.assignee)", fallbackReview)
                            }
                        }
                        self.scheduleReturnIfNeeded(
                            alreadyOpen: alreadyOpen,
                            config: config,
                            prevId: currentOpenId,
                            prevTitle: currentOpenTitle,
                            targetId: target.entry.info.id,
                            onScheduleReturn: onScheduleReturn
                        )
                        return
                    }
                }
                self.lock.lock()
                self.waitHumanNotified[target.task.trackingKey] = Date()
                self.lock.unlock()
                let review = PendingReviewItem(
                    key: "swarm_wait:\(target.task.trackingKey)",
                    timestamp: Date(),
                    conversationId: target.entry.info.id,
                    conversationTitle: target.entry.info.title,
                    toolName: verdict.source == "poisoned_guard" ? "策略封禁(已拉黑)" : "Swarm #\(target.task.taskId)",
                    tier: verdict.source == "poisoned_guard" ? "SWARM-Poisoned" : "SWARM-WaitHuman",
                    reason: "[\(verdict.source)] \(verdict.reason)",
                    isErrorAlert: true,
                    handoffPrompt: handoffPrompt,
                    handoffProjectPath: target.task.projectPath.isEmpty ? nil : target.task.projectPath
                )
                onEvent("ALERT", verdict.source == "poisoned_guard" ? "旧会话被封禁已拉黑: \(target.task.assignee)" : "Swarm 需人工: \(target.task.assignee)", review)

            case .done:
                self.lock.lock()
                self.waitHumanNotified[target.task.trackingKey] = Date()
                self.lock.unlock()
                Logger.log("SWARM", "[\(verdict.source)] 判定 \(target.task.assignee) #\(target.task.taskId) 已完成，无需续跑: \(verdict.reason)")
            }

            self.scheduleReturnIfNeeded(
                alreadyOpen: alreadyOpen,
                config: config,
                prevId: currentOpenId,
                prevTitle: currentOpenTitle,
                targetId: target.entry.info.id,
                onScheduleReturn: onScheduleReturn
            )
        }

        if cfg.isLLMEnabled && cfg.isLLMConfigured {
            SwarmResumeJudge.evaluateWithRelayLLM(cfg: cfg, task: target.task, snapshot: chatSnap) { verdict in
                runOnScanQueue {
                    finishVerdict(verdict)
                }
            }
        } else {
            let verdict = SwarmResumeJudge.evaluateByRules(task: target.task, snapshot: chatSnap, defaultReply: cfg.replyText)
            finishVerdict(verdict)
        }
    }

    // MARK: - 优先级 2A（默认）：已开跑看板新解锁 RUNNABLE 任务 -> 自动换新干净窗口接力（彻底避免长上下文压缩触发 POLICY_DECISION_DENY）

    private func selectBoardForFreshRespawn(
        boards: [SwarmBoardSnapshot],
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool,
        isUserInteracting: Bool
    ) -> SwarmBoardSnapshot? {
        // 开新窗需短暂切前景约 2-3s：非手动触发时严格要求用户键鼠空闲 >= idleBeforeRespawnSec
        if !forced {
            if isUserInteracting { return nil }
            let idleSec = AXHelper.secondsSinceLastUserInput()
            if idleSec < cfg.idleBeforeRespawnSec { return nil }
        }

        // 仅对「已开跑过（knownWorkerNames 非空）」且有 RUNNABLE 任务的活跃看板生效，绝不擅自启动未开工的新看板
        for board in boards {
            guard !board.knownWorkerNames.isEmpty,
                  !board.runnableTasks.isEmpty,
                  !board.projectPath.isEmpty else { continue }

            lock.lock()
            let hist = respawnHistory[board.boardFile]
            let recent = (recentBoardRespawns[board.boardFile] ?? []).filter { now.timeIntervalSince($0) < 90.0 }
            recentBoardRespawns[board.boardFile] = recent
            lock.unlock()

            // 单看板并发上限保护：当前在跑 + 最近 90s 内刚开出的新窗 < maxConcurrentWorkersPerBoard
            let effectiveBusy = board.inProgressTasks.count + recent.count
            if effectiveBusy >= cfg.maxConcurrentWorkersPerBoard { continue }
            // 不开超过当前待领任务数的多余新窗
            if recent.count >= board.runnableTasks.count { continue }
            // 单看板换新窗总次数熔断
            if let h = hist, h.count >= cfg.maxRespawnsPerBoard { continue }
            // 同看板两次开新窗冷却期（手动触发最少也防 25s 连点重开）
            let minCd = forced ? 25.0 : cfg.respawnCooldownSec
            if let h = hist, now.timeIntervalSince(h.lastAt) < minCd { continue }

            return board
        }
        return nil
    }

    private func handleFreshWindowRespawn(
        board: SwarmBoardSnapshot,
        sidebarEntries: [DeepSidebarEntry],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        currentOpenId: String?,
        currentOpenTitle: String?,
        isCancelled: @escaping () -> Bool,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        let newWorkerName = nextFreshWorkerName(for: board, sidebarEntries: sidebarEntries)
        let trackKey = "respawn:\(board.boardFile):\(newWorkerName)"

        lock.lock()
        inFlightTaskKey = trackKey
        var spawnedSet = spawnedNamesByBoard[board.boardFile] ?? []
        spawnedSet.insert(newWorkerName)
        spawnedNamesByBoard[board.boardFile] = spawnedSet
        lock.unlock()

        Logger.log("SWARM-RESPAWN", "🚀 看板「\(board.swarmName)」有 \(board.runnableTasks.count) 个可执行任务（当前在跑 \(board.inProgressTasks.count)/\(cfg.maxConcurrentWorkersPerBoard)），开始换新干净窗口「\(newWorkerName)」接力...")

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            defer { self.releaseInFlight() }
            guard !isCancelled() else { return }

            let nodeCandidates = ["/usr/local/bin/node", "/opt/homebrew/bin/node"]
            guard let nodeBin = nodeCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                Logger.log("SWARM-WARN", "未找到 node 可执行文件，无法自动换新窗口。")
                return
            }
            guard let scriptPath = CleanWindowHandoffLauncher.resolveLaunchCliScriptPath() else {
                Logger.log("SWARM-WARN", "未找到 launch_cli.js，无法自动换新窗口。")
                return
            }

            var args: [String] = [
                scriptPath,
                "1",
                board.projectPath,
                "--swarm", board.swarmName,
                "--names", newWorkerName,
                "--cli",
                "--no-return"
            ]
            if let handoverTask = board.runnableTasks.first(where: { $0.isHandover }) {
                args.append(contentsOf: ["--task", String(handoverTask.taskId)])
                if let brief = handoverTask.handoverBrief, !brief.isEmpty {
                    args.append(contentsOf: ["--focus", brief])
                }
                Logger.log("SWARM-RESPAWN", "📌 检测到检查点接力任务 #\(handoverTask.taskId)，将定向注入交接上下文至新窗「\(newWorkerName)」")
            }
            if config.dryRun {
                args.append("--dry-run")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: nodeBin)
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let termSem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in termSem.signal() }

            do {
                try proc.run()
            } catch {
                Logger.log("SWARM-WARN", "启动新窗口进程失败: \(error.localizedDescription)")
                return
            }

            // 异步并发排空 stdout/stderr，避免子进程输出超 64KB 引发管道死锁
            let ioLock = NSLock()
            var outData = Data()
            var errData = Data()
            let ioGroup = DispatchGroup()

            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock()
                outData = d
                ioLock.unlock()
                ioGroup.leave()
            }
            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock()
                errData = d
                ioLock.unlock()
                ioGroup.leave()
            }

            if termSem.wait(timeout: .now() + 90.0) == .timedOut {
                proc.terminate()
                _ = ioGroup.wait(timeout: .now() + 1.5)
                ioLock.lock()
                let errTail = String((String(data: errData, encoding: .utf8) ?? "").suffix(240))
                ioLock.unlock()
                Logger.log("SWARM-WARN", "⚠️ 换新窗口「\(newWorkerName)」超时 (90s): \(AXHelper.normalizeText(errTail, maxLength: 200))")
                self.lock.lock()
                let prev = self.respawnHistory[board.boardFile]?.count ?? 0
                self.respawnHistory[board.boardFile] = (prev, Date())
                self.lock.unlock()
                if let pid = currentOpenId, !pid.isEmpty, config.returnToPreviousConversation {
                    onScheduleReturn(pid, currentOpenTitle ?? "", nil)
                }
                return
            }

            _ = ioGroup.wait(timeout: .now() + 3.0)
            ioLock.lock()
            let outStr = String(data: outData, encoding: .utf8) ?? ""
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            ioLock.unlock()
            let ok = (proc.terminationStatus == 0)

            if ok {
                let now = Date()
                self.lock.lock()
                let prev = self.respawnHistory[board.boardFile]?.count ?? 0
                self.respawnHistory[board.boardFile] = (prev + 1, now)
                var arr = self.recentBoardRespawns[board.boardFile] ?? []
                arr.append(now)
                self.recentBoardRespawns[board.boardFile] = arr
                self.lock.unlock()

                let modeTag = config.dryRun ? "[DRY-RUN] " : ""
                Logger.log("SWARM-RESPAWN", "✅ \(modeTag)已换新干净窗口「\(newWorkerName)」接力「\(board.swarmName)」（第 \(prev + 1)/\(cfg.maxRespawnsPerBoard) 次换窗）")
                onEvent("SWARM_RESPAWNED", "\(modeTag)换新窗 \(newWorkerName) 接新任务", nil)
            } else {
                let detail = AXHelper.normalizeText(!errStr.isEmpty ? errStr : outStr, maxLength: 200)
                Logger.log("SWARM-WARN", "⚠️ 换新窗口「\(newWorkerName)」失败 (exit=\(proc.terminationStatus)): \(detail)")
                // 记录一次冷却时间戳防失败死循环
                self.lock.lock()
                let prev = self.respawnHistory[board.boardFile]?.count ?? 0
                self.respawnHistory[board.boardFile] = (prev, Date())
                self.lock.unlock()
            }

            if let pid = currentOpenId, !pid.isEmpty, config.returnToPreviousConversation {
                onScheduleReturn(pid, currentOpenTitle ?? "", nil)
            }
        }
    }

    // MARK: - 优先级 2B（降级选项）：看板新解锁 RUNNABLE 任务 -> 仅唤醒未满寿 (< maxTasksPerSession) 且未被封禁的年轻空闲 Worker

    private func selectTopIdleWakeupTarget(
        boards: [SwarmBoardSnapshot],
        in entries: [DeepSidebarEntry],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool
    ) -> (board: SwarmBoardSnapshot, entry: DeepSidebarEntry)? {
        let runnableBoards = boards.filter { !$0.runnableTasks.isEmpty && !$0.knownWorkerNames.isEmpty }
        guard !runnableBoards.isEmpty else { return nil }

        // 先按已完成任务数从少到多、蓝点优先、侧边栏位置靠上优先筛选年轻会话
        var eligible: [(board: SwarmBoardSnapshot, entry: DeepSidebarEntry, completed: Int, sidebarIdx: Int)] = []

        for board in runnableBoards {
            lock.lock()
            let recent = (recentBoardWakes[board.boardFile] ?? []).filter { now.timeIntervalSince($0) < 45.0 }
            recentBoardWakes[board.boardFile] = recent
            lock.unlock()
            if !forced && recent.count >= board.runnableTasks.count {
                continue
            }

            let busyAssignees = Set(board.inProgressTasks.map { $0.assignee.lowercased() })
            let sig = board.runnableSignature

            for (idx, entry) in entries.enumerated() {
                guard !entry.info.isInProgress && !entry.info.isFlagged else { continue }
                guard !config.isConversationExcluded(id: entry.info.id, title: entry.info.title) else { continue }
                guard !isPoisoned(conversationId: entry.info.id, title: entry.info.title) else { continue }
                guard entryBelongsToBoard(entry.info.title, board: board, allBoards: boards) else { continue }
                let tLow = entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if busyAssignees.contains(tLow) { continue }

                // 寿命上限：已经干满 maxTasksPerSession（默认 2）个任务的老长会话自动退役，绝不再复用！
                let doneCount = board.completedCount(for: entry.info.title)
                if doneCount >= cfg.maxTasksPerSession { continue }

                let wakeKey = "wake:\(board.boardFile):\(entry.info.id):\(sig)"
                let workerCooldownKey = "wake_worker:\(board.boardFile):\(entry.info.id)"
                lock.lock()
                let sigHist = wakeHistory[wakeKey]
                let workerHist = wakeHistory[workerCooldownKey]
                lock.unlock()

                if let sh = sigHist, sh.count >= 2 { continue }
                let minCooldown = forced ? 60.0 : cfg.cooldownPerTaskSec
                if let wh = workerHist, now.timeIntervalSince(wh.lastAt) < minCooldown { continue }

                eligible.append((board, entry, doneCount, idx))
            }
        }

        eligible.sort { a, b in
            if a.completed != b.completed { return a.completed < b.completed }
            if a.entry.info.isReady != b.entry.info.isReady {
                return a.entry.info.isReady && !b.entry.info.isReady
            }
            return a.sidebarIdx < b.sidebarIdx
        }
        guard let top = eligible.first else { return nil }
        return (top.board, top.entry)
    }

    private func handleIdleWakeupTarget(
        board: SwarmBoardSnapshot,
        entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        config: Config,
        cfg: SwarmAutoResumeConfig,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        forced: Bool,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        let sig = board.runnableSignature
        let wakeKey = "wake:\(board.boardFile):\(entry.info.id):\(sig)"
        let workerCooldownKey = "wake_worker:\(board.boardFile):\(entry.info.id)"

        lock.lock()
        inFlightTaskKey = wakeKey
        lock.unlock()
        defer { releaseInFlight() }

        let alreadyOpen = entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-WARN", "后台切至待唤醒 Worker「\(entry.info.title)」失败")
                return
            }
            usleep(550_000)
        }

        guard !isCancelled() else { return }
        let liveWins = windowsProvider()
        let activeWins = liveWins.isEmpty ? candidateWindows : liveWins

        // 发送前二次核验：确认未被打断且当前窗口标题确实是目标 Worker，绝不误发到其他会话
        if !forced && isUserInteractingProvider(activeWins) {
            Logger.log("SWARM-WAKE", "检测到用户正在操作目标应用，推迟唤醒「\(entry.info.title)」")
            return
        }
        let liveTitles = activeWins.map { AXHelper.normalizeText(AXHelper.title($0)) }
        if !AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles) {
            Logger.log("SWARM-WARN", "唤醒发送前核验当前窗口已不在「\(entry.info.title)」，取消本轮发送以防误发")
            return
        }

        let chatSnap = SwarmChatInspector.inspectActiveChat(in: activeWins)
        if chatSnap.isStreaming {
            Logger.log("SWARM-WAKE", "「\(entry.info.title)」已恢复运行，无需唤醒。")
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            return
        }

        // 安全硬护栏：策略封禁 / 额度耗尽 / 系统权限弹窗绝不唤醒
        if let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap) {
            if hard.source == "poisoned_guard" {
                markPoisoned(conversationId: entry.info.id, title: entry.info.title)
                Logger.log("SWARM-POISON", "🚫 唤醒体检发现旧会话「\(entry.info.title)」已被策略永久封禁，已拉黑。")
            } else {
                Logger.log("SWARM-WAKE", "跳过唤醒「\(entry.info.title)」: \(hard.reason)")
            }
            lock.lock()
            wakeHistory[workerCooldownKey] = ((wakeHistory[workerCooldownKey]?.count ?? 0) + 1, Date())
            lock.unlock()
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            return
        }

        // 唤醒词故意不写死具体任务号，要求调用不带 --task 的 swarmctl claim 由跨进程原子锁动态分配，彻底避免撞号
        let wakePrompt: String
        if !cfg.customWakeupReplyText.isEmpty {
            wakePrompt = cfg.customWakeupReplyText
        } else {
            wakePrompt = "看板「\(board.swarmName)」已解锁 \(board.runnableTasks.count) 个可执行任务，请直接执行不带 --task 参数的 swarmctl claim 自动领取下一个可执行任务并继续推进。"
        }

        let res = SwarmChatInspector.sendBackgroundReply(
            text: wakePrompt,
            in: activeWins,
            dryRun: config.dryRun,
            existingSnapshot: chatSnap,
            isCancelled: isCancelled
        )
        if res.sent {
            let now = Date()
            lock.lock()
            let prevSig = wakeHistory[wakeKey]?.count ?? 0
            wakeHistory[wakeKey] = (prevSig + 1, now)
            wakeHistory[workerCooldownKey] = ((wakeHistory[workerCooldownKey]?.count ?? 0) + 1, now)
            var arr = recentBoardWakes[board.boardFile] ?? []
            arr.append(now)
            recentBoardWakes[board.boardFile] = arr
            lock.unlock()
            Logger.log("SWARM-WAKE", "✅ 已唤醒空闲 Worker「\(entry.info.title)」认领「\(board.swarmName)」新任务（当前 runnable=\(board.runnableTasks.count)）: \(res.note)")
            onEvent("SWARM_WOKEN", "唤醒 \(entry.info.title) 领新任务（\(board.runnableTasks.count) 个可领）", nil)
        } else {
            Logger.log("SWARM-WARN", "⚠️ 唤醒空闲 Worker「\(entry.info.title)」未完成: \(res.note)")
        }

        scheduleReturnIfNeeded(
            alreadyOpen: alreadyOpen,
            config: config,
            prevId: currentOpenId,
            prevTitle: currentOpenTitle,
            targetId: entry.info.id,
            onScheduleReturn: onScheduleReturn
        )
    }

    // MARK: - 优先级 3：所有蓝点（准备就绪）会话逐一核查与清理（自上而下）

    private func selectNextBlueDotTarget(
        entries: [DeepSidebarEntry],
        boards: [SwarmBoardSnapshot],
        config: Config,
        cfg: SwarmAutoResumeConfig,
        now: Date,
        forced: Bool
    ) -> (entry: DeepSidebarEntry, isSwarmWorker: Bool)? {
        let busyAssignees = Set(boards.flatMap { $0.inProgressTasks }.map { $0.assignee.lowercased() })

        for entry in entries {
            // 必须带有蓝色圆点（准备就绪 / Ready），且未在跑、无红旗、非当前已打开会话
            guard entry.info.isReady, !entry.info.isInProgress, !entry.info.isFlagged, !entry.info.isSelected else {
                continue
            }
            guard !config.isConversationExcluded(id: entry.info.id, title: entry.info.title) else { continue }
            guard !isPoisoned(conversationId: entry.info.id, title: entry.info.title) else { continue }

            let isSwarm = isAnySwarmWorkerTitle(entry.info.title, boards: boards)
            // 若该 Swarm Worker 仍挂着 in_progress 任务，留给优先级 1 处理，不在优先级 3 误清蓝点
            if isSwarm && busyAssignees.contains(entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                continue
            }

            let key = "bluedot:\(entry.info.id)"
            lock.lock()
            let prevInspected = blueDotInspected[entry.info.id]
            let hist = resumeHistory[key]
            lock.unlock()

            if !forced, let prev = prevInspected, now.timeIntervalSince(prev.checkedAt) < 600.0 {
                continue
            }
            if !isSwarm, let h = hist, h.count >= cfg.maxResumesPerTask {
                continue
            }
            if !isSwarm, !forced, let h = hist, now.timeIntervalSince(h.lastAt) < cfg.cooldownPerTaskSec {
                continue
            }
            return (entry, isSwarm)
        }
        return nil
    }

    /// 核查并清理已完工/休眠的 Swarm Worker 蓝点：进入确认是否被策略封禁或异常；若正常完工，点入后蓝点自动清除并切回原会话
    private func handleFinishedSwarmBlueDotCheck(
        entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        config: Config,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        let trackKey = "swarm_bluedot:\(entry.info.id)"
        lock.lock()
        inFlightTaskKey = trackKey
        lock.unlock()
        defer { releaseInFlight() }

        let alreadyOpen = entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-BLUEDOT", "后台切至已完工 Swarm 蓝点「\(entry.info.title)」失败")
                return
            }
            usleep(480_000)
        }

        guard !isCancelled() else { return }
        let liveWins = windowsProvider()
        let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWins.isEmpty ? candidateWindows : liveWins)
        let fp = buildReplyFingerprint(chatSnap)

        if let hard = SwarmResumeJudge.hardPreFilterSnapshot(chatSnap) {
            lock.lock()
            blueDotInspected[entry.info.id] = (fp, .waitHuman, Date())
            lock.unlock()
            if hard.source == "poisoned_guard" {
                markPoisoned(conversationId: entry.info.id, title: entry.info.title)
                Logger.log("SWARM-POISON", "🚫 蓝点体检发现「\(entry.info.title)」已被策略永久封禁 (POLICY_DECISION_DENY)，已拉黑旧会话并清除蓝点。")
                let extracted = SwarmResumeJudge.extractStructuredHandoff(from: chatSnap.lastAssistantReply)
                let hp = SwarmResumeJudge.buildCleanWindowHandoffPrompt(
                    title: entry.info.title,
                    reply: chatSnap.lastAssistantReply,
                    task: nil
                )
                let review = PendingReviewItem(
                    key: "poison:\(entry.info.id)",
                    timestamp: Date(),
                    conversationId: entry.info.id,
                    conversationTitle: entry.info.title,
                    toolName: "策略封禁(已拉黑)",
                    tier: "SWARM-Poisoned",
                    reason: hard.reason,
                    isErrorAlert: true,
                    handoffPrompt: hp,
                    handoffProjectPath: extracted?.projectPath ?? extracted?.worktreePath
                )
                onEvent("ALERT", "旧会话被封禁已拉黑: \(entry.info.title)", review)
            } else {
                Logger.log("SWARM-BLUEDOT", "⚠️ 已完工 Swarm 蓝点「\(entry.info.title)」含硬警告: \(hard.reason)")
            }
        } else {
            lock.lock()
            blueDotInspected[entry.info.id] = (fp, .done, Date())
            lock.unlock()
            Logger.log("SWARM-BLUEDOT", "✅ 已核查并清除已完工 Swarm 蓝点「\(entry.info.title)」（无 in_progress 任务，无异常）")
            onEvent("SWARM_INFO", "已核查清蓝点「\(AXHelper.normalizeText(entry.info.title, maxLength: 20))」", nil)
        }

        scheduleReturnIfNeeded(
            alreadyOpen: alreadyOpen,
            config: config,
            prevId: currentOpenId,
            prevTitle: currentOpenTitle,
            targetId: entry.info.id,
            onScheduleReturn: onScheduleReturn
        )
    }

    private func handleGeneralBlueDotTarget(
        entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        config: Config,
        cfg: SwarmAutoResumeConfig,
        windowTitles: [String],
        candidateWindows: [AXUIElement],
        currentOpenId: String?,
        currentOpenTitle: String?,
        forced: Bool,
        isCancelled: @escaping () -> Bool,
        windowsProvider: @escaping () -> [AXUIElement],
        isUserInteractingProvider: @escaping ([AXUIElement]) -> Bool,
        findLiveSidebarButton: @escaping (String, String) -> AXUIElement?,
        runOnScanQueue: @escaping (@escaping () -> Void) -> Void,
        onEvent: @escaping (String, String, PendingReviewItem?) -> Void,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        let trackKey = "bluedot:\(entry.info.id)"
        lock.lock()
        inFlightTaskKey = trackKey
        lock.unlock()

        let alreadyOpen = entry.info.isSelected ||
            AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: windowTitles)

        if !alreadyOpen {
            let switched = SwarmSidebarScanner.activateEntry(
                entry,
                scrollBar: scrollBar,
                windowsProvider: windowsProvider,
                findLiveSidebarButton: findLiveSidebarButton
            )
            if !switched {
                Logger.log("SWARM-BLUEDOT", "后台切至蓝点会话「\(entry.info.title)」失败")
                releaseInFlight()
                return
            }
            usleep(550_000)
        }

        let liveWinsNow = windowsProvider()
        let chatSnap = SwarmChatInspector.inspectActiveChat(in: liveWinsNow.isEmpty ? candidateWindows : liveWinsNow)
        if chatSnap.isStreaming {
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            releaseInFlight()
            return
        }

        let fp = buildReplyFingerprint(chatSnap)
        lock.lock()
        let sameAsLast = (blueDotInspected[entry.info.id]?.fingerprint == fp)
        lock.unlock()
        if sameAsLast && !forced {
            scheduleReturnIfNeeded(alreadyOpen: alreadyOpen, config: config, prevId: currentOpenId, prevTitle: currentOpenTitle, targetId: entry.info.id, onScheduleReturn: onScheduleReturn)
            releaseInFlight()
            return
        }

        let finishVerdict: (SwarmJudgeVerdict) -> Void = { [weak self] verdict in
            guard let self = self else { return }
            defer { self.releaseInFlight() }
            guard !isCancelled() else { return }

            Logger.log("SWARM-BLUEDOT", "[\(verdict.source)] 蓝点「\(entry.info.title)」 -> \(verdict.action.rawValue) | 原因: \(verdict.reason)")
            self.lock.lock()
            self.blueDotInspected[entry.info.id] = (fp, verdict.action, Date())
            self.lock.unlock()

            switch verdict.action {
            case .continue:
                let liveWindows = windowsProvider()
                guard !liveWindows.isEmpty else { return }
                if !forced && isUserInteractingProvider(liveWindows) {
                    Logger.log("SWARM-BLUEDOT", "检测到用户正在操作目标应用，推迟蓝点会话「\(entry.info.title)」续跑")
                    return
                }
                let liveTitles = liveWindows.map { AXHelper.normalizeText(AXHelper.title($0)) }
                if !AXHelper.windowTitleMatchesConversation(convTitle: entry.info.title, windowTitles: liveTitles) {
                    guard SwarmSidebarScanner.activateEntry(entry, scrollBar: scrollBar, windowsProvider: windowsProvider, findLiveSidebarButton: findLiveSidebarButton) else {
                        return
                    }
                    usleep(450_000)
                }
                guard !isCancelled() else { return }
                let res = SwarmChatInspector.sendBackgroundReply(
                    text: verdict.reply,
                    in: liveWindows,
                    dryRun: config.dryRun,
                    isCancelled: isCancelled
                )
                if res.sent {
                    self.lock.lock()
                    let prevCount = self.resumeHistory[trackKey]?.count ?? 0
                    self.resumeHistory[trackKey] = (prevCount + 1, Date())
                    self.lock.unlock()
                    Logger.log("SWARM-RESUME", "✅ 蓝点会话「\(entry.info.title)」第 \(prevCount + 1)/\(cfg.maxResumesPerTask) 次续跑成功: \(res.note) | \(verdict.reason)")
                    onEvent("SWARM_RESUMED", "续跑蓝点「\(AXHelper.normalizeText(entry.info.title, maxLength: 20))」", nil)
                } else {
                    Logger.log("SWARM-WARN", "⚠️ 蓝点会话「\(entry.info.title)」续跑未完成: \(res.note)")
                }

            case .waitHuman:
                var standalonePrompt: String? = nil
                var standaloneProject: String? = nil
                if verdict.source == "poisoned_guard" {
                    self.markPoisoned(conversationId: entry.info.id, title: entry.info.title)
                    Logger.log("SWARM-POISON", "🚫 蓝点会话「\(entry.info.title)」已被策略永久封禁，已拉黑。")
                    let extracted = SwarmResumeJudge.extractStructuredHandoff(from: chatSnap.lastAssistantReply)
                    let prompt = SwarmResumeJudge.buildCleanWindowHandoffPrompt(
                        title: entry.info.title,
                        reply: chatSnap.lastAssistantReply,
                        task: nil
                    )
                    standalonePrompt = prompt
                    standaloneProject = extracted?.projectPath ?? extracted?.worktreePath

                    // 非 Swarm 单窗会话：仅当回复包含显式 <<<HANDOFF_PROMPT>>> / <<<SWARM_HANDOFF>>> 交接块且用户空闲时自动换干净新窗（每会话限 1 次）
                    self.lock.lock()
                    let alreadyHanded = self.poisonedHandoverAttempted.contains(entry.info.id)
                    let shouldAutoSpawn = (extracted?.hasExplicitBlock == true) && cfg.isRespawnFreshWindowEnabled && !alreadyHanded
                    if shouldAutoSpawn && (forced || AXHelper.secondsSinceLastUserInput() >= cfg.idleBeforeRespawnSec) {
                        self.poisonedHandoverAttempted.insert(entry.info.id)
                    }
                    self.lock.unlock()

                    if shouldAutoSpawn && (forced || AXHelper.secondsSinceLastUserInput() >= cfg.idleBeforeRespawnSec) {
                        Logger.log("SWARM-RESPAWN", "🚀 检测到非 Swarm 会话「\(entry.info.title)」含标准交接块，自动开干净新窗无缝接力...")
                        CleanWindowHandoffLauncher.launchStandalonePrompt(
                            name: "handoff-\(AXHelper.normalizeText(entry.info.title, maxLength: 18))",
                            prompt: prompt,
                            projectPath: standaloneProject,
                            dryRun: config.dryRun,
                            ignoreKeyboardGuard: forced
                        ) { ok, note in
                            if ok {
                                Logger.log("SWARM-RESPAWN", "✅ 非 Swarm 会话自动开干净新窗接力成功: \(note)")
                                onEvent("SWARM_RESPAWNED", "自动换干净新窗接力「\(AXHelper.normalizeText(entry.info.title, maxLength: 16))」", nil)
                            } else {
                                Logger.log("SWARM-WARN", "⚠️ 非 Swarm 会话自动开新窗失败: \(note)")
                                let fallback = PendingReviewItem(
                                    key: "bluedot_wait:\(entry.info.id)",
                                    timestamp: Date(),
                                    conversationId: entry.info.id,
                                    conversationTitle: entry.info.title,
                                    toolName: "策略封禁(待一键接力)",
                                    tier: "SWARM-Poisoned",
                                    reason: "已提取交接提示词，可一键开新窗或复制 (\(AXHelper.normalizeText(note, maxLength: 48)))",
                                    isErrorAlert: true,
                                    handoffPrompt: prompt,
                                    handoffProjectPath: standaloneProject
                                )
                                onEvent("ALERT", "策略封禁待接力: \(AXHelper.normalizeText(entry.info.title, maxLength: 20))", fallback)
                            }
                        }
                        self.scheduleReturnIfNeeded(
                            alreadyOpen: alreadyOpen,
                            config: config,
                            prevId: currentOpenId,
                            prevTitle: currentOpenTitle,
                            targetId: entry.info.id,
                            onScheduleReturn: onScheduleReturn
                        )
                        return
                    }
                }
                let review = PendingReviewItem(
                    key: "bluedot_wait:\(entry.info.id)",
                    timestamp: Date(),
                    conversationId: entry.info.id,
                    conversationTitle: entry.info.title,
                    toolName: verdict.source == "poisoned_guard" ? "策略封禁(已拉黑)" : "蓝点会话需确认",
                    tier: verdict.source == "poisoned_guard" ? "SWARM-Poisoned" : "BlueDot-WaitHuman",
                    reason: "[\(verdict.source)] \(verdict.reason)",
                    isErrorAlert: true,
                    handoffPrompt: standalonePrompt,
                    handoffProjectPath: standaloneProject
                )
                onEvent("ALERT", "蓝点需人工: \(AXHelper.normalizeText(entry.info.title, maxLength: 20))", review)

            case .done:
                // 正常完成的普通对话：静默记录，不弹窗打扰
                break
            }

            self.scheduleReturnIfNeeded(
                alreadyOpen: alreadyOpen,
                config: config,
                prevId: currentOpenId,
                prevTitle: currentOpenTitle,
                targetId: entry.info.id,
                onScheduleReturn: onScheduleReturn
            )
        }

        if cfg.isLLMEnabled && cfg.isLLMConfigured {
            SwarmResumeJudge.evaluateGeneralBlueDotWithRelayLLM(cfg: cfg, title: entry.info.title, snapshot: chatSnap) { verdict in
                runOnScanQueue {
                    finishVerdict(verdict)
                }
            }
        } else {
            let verdict = SwarmResumeJudge.evaluateGeneralBlueDotByRules(title: entry.info.title, snapshot: chatSnap, defaultReply: cfg.replyText)
            finishVerdict(verdict)
        }
    }

    // MARK: - 内部辅助方法

    private func buildReplyFingerprint(_ snap: GeminiChatTurnSnapshot) -> String {
        let head = String(snap.lastAssistantReply.prefix(120))
        let tail = String(snap.lastAssistantReply.suffix(120))
        return "\(snap.lastAssistantReply.count)|\(head)|\(tail)|\(snap.errorBanner ?? "")"
    }

    private func releaseInFlight() {
        lock.lock()
        inFlightTaskKey = nil
        lock.unlock()
    }

    private func scheduleReturnIfNeeded(
        alreadyOpen: Bool,
        config: Config,
        prevId: String?,
        prevTitle: String?,
        targetId: String,
        onScheduleReturn: @escaping (String, String, String?) -> Void
    ) {
        guard !alreadyOpen,
              config.returnToPreviousConversation,
              let pid = prevId, !pid.isEmpty, pid != targetId else { return }
        onScheduleReturn(pid, prevTitle ?? "", targetId)
    }

    /// 判断侧边栏标题是否属于某个指定 Swarm 看板的 Worker（兼容已知 agent 名及 `<swarmName>-w<数字>` 命名规范；超长省略号截断时强制全局唯一匹配防跨看板误归属）
    func entryBelongsToBoard(
        _ rawTitle: String,
        board: SwarmBoardSnapshot,
        allBoards: [SwarmBoardSnapshot]? = nil
    ) -> Bool {
        let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !t.isEmpty else { return false }

        let strippedEllipsis: String = {
            if t.hasSuffix("...") { return String(t.dropLast(3)) }
            if t.hasSuffix("…") { return String(t.dropLast(1)) }
            return t
        }()
        let isTruncated = (strippedEllipsis != t)

        // 1) 精确匹配已知 Worker 名或 `<swarmName>-w<数字>`
        for name in board.knownWorkerNames {
            if t == name.lowercased() { return true }
        }
        let prefix = "\(board.swarmName.lowercased())-w"
        if t.hasPrefix(prefix) {
            let suffix = String(t.dropFirst(prefix.count))
            if !suffix.isEmpty && suffix.allSatisfy({ $0.isNumber }) {
                return true
            }
        }

        // 2) 省略号截断匹配：要求前缀 >= 8 字符，且在全部看板中仅唯一命中当前这 1 个看板
        if isTruncated && strippedEllipsis.count >= 8 {
            let hitsThisBoard = board.knownWorkerNames.contains { $0.lowercased().hasPrefix(strippedEllipsis) }
            guard hitsThisBoard else { return false }
            if let boards = allBoards {
                let matchedBoardFiles = Set(boards.filter { b in
                    b.knownWorkerNames.contains { $0.lowercased().hasPrefix(strippedEllipsis) } ||
                    "\(b.swarmName.lowercased())-w".hasPrefix(strippedEllipsis)
                }.map { $0.boardFile })
                if matchedBoardFiles.count > 1 {
                    return false
                }
            }
            return true
        }
        return false
    }

    func isAnySwarmWorkerTitle(_ rawTitle: String, boards: [SwarmBoardSnapshot]) -> Bool {
        for b in boards {
            if entryBelongsToBoard(rawTitle, board: b) { return true }
        }
        // 兜底匹配通用 Swarm Worker 命名后缀 `-w1`..`-w99`（防止刚创建未落盘的 Worker 被误判为普通聊天）
        let t = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if t.range(of: #"^.+-w\d{1,2}$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    /// 精确匹配侧边栏会话标题与 Swarm Worker 名（兼容 Gemini 侧边栏截断省略号）
    private func matchDeepSidebarEntry(
        for assignee: String,
        in entries: [DeepSidebarEntry]
    ) -> DeepSidebarEntry? {
        let wanted = assignee.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !wanted.isEmpty else { return nil }

        if let exact = entries.first(where: { $0.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == wanted }) {
            return exact
        }
        let prefixHits = entries.filter { entry in
            var t = entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if t.hasSuffix("...") { t = String(t.dropLast(3)) }
            else if t.hasSuffix("…") { t = String(t.dropLast(1)) }
            else { return false }
            return t.count >= 8 && wanted.hasPrefix(t)
        }
        return prefixHits.count == 1 ? prefixHits.first : nil
    }
}

// ============================================================================
// MARK: - 干净新窗交接启动器（供 SwarmCoordinator 与 MenuBarController 共用）
// ============================================================================

enum CleanWindowHandoffLauncher {
    static func resolveLaunchCliScriptPath() -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path as NSString
        let candidates = [
            "/opt/homebrew/lib/gemini-mcp/swarm_mcp/src/launch_cli.js",
            "/usr/local/lib/gemini-mcp/swarm_mcp/src/launch_cli.js",
            home.appendingPathComponent(".local/lib/gemini-mcp/swarm_mcp/src/launch_cli.js")
        ]
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    static func launchSwarmHandover(
        boardProject: String,
        swarmName: String,
        workerName: String?,
        taskId: Int,
        focus: String?,
        releaseHandover: Bool,
        dryRun: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let nodeCandidates = ["/usr/local/bin/node", "/opt/homebrew/bin/node"]
            guard let nodeBin = nodeCandidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
                completion(false, "node_not_found")
                return
            }
            guard let scriptPath = resolveLaunchCliScriptPath() else {
                completion(false, "launch_cli_not_found")
                return
            }
            var args: [String] = [
                scriptPath,
                "1",
                boardProject,
                "--swarm", swarmName,
                "--task", String(taskId),
                "--cli",
                "--no-return"
            ]
            if let wn = workerName, !wn.isEmpty {
                args.append(contentsOf: ["--names", wn])
            }
            if let f = focus, !f.isEmpty {
                args.append(contentsOf: ["--focus", String(f.prefix(1200))])
            }
            if releaseHandover {
                args.append("--release-handover")
            }
            if dryRun {
                args.append("--dry-run")
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: nodeBin)
            proc.arguments = args
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            proc.environment = env

            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let termSem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in termSem.signal() }
            do {
                try proc.run()
            } catch {
                completion(false, error.localizedDescription)
                return
            }

            let ioLock = NSLock()
            var outData = Data()
            var errData = Data()
            let ioGroup = DispatchGroup()
            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock(); outData = d; ioLock.unlock(); ioGroup.leave()
            }
            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock(); errData = d; ioLock.unlock(); ioGroup.leave()
            }

            if termSem.wait(timeout: .now() + 90.0) == .timedOut {
                proc.terminate()
                _ = ioGroup.wait(timeout: .now() + 1.5)
                completion(false, "timeout_90s")
                return
            }
            _ = ioGroup.wait(timeout: .now() + 2.0)
            ioLock.lock()
            let outStr = String(data: outData, encoding: .utf8) ?? ""
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            ioLock.unlock()
            let ok = (proc.terminationStatus == 0)
            let detail = AXHelper.normalizeText(ok ? outStr : (!errStr.isEmpty ? errStr : outStr), maxLength: 180)
            completion(ok, detail.isEmpty ? (ok ? "ok" : "exit=\(proc.terminationStatus)") : detail)
        }
    }

    static func launchStandalonePrompt(
        name: String,
        prompt: String,
        projectPath: String?,
        dryRun: Bool,
        ignoreKeyboardGuard: Bool,
        completion: @escaping (Bool, String) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async {
            let binPath = BrandDefaults.launcherBinaryPath
            guard FileManager.default.isExecutableFile(atPath: binPath) else {
                completion(false, "launcher_binary_missing")
                return
            }
            var payload: [String: Any] = [
                "workers": [["name": name, "prompt": prompt]],
                "autoSend": true,
                "autoRename": false,
                "requireTaskMode": true,
                "returnToPreviousChat": false,
                "ignoreKeyboardGuard": ignoreKeyboardGuard,
                "dryRun": dryRun
            ]
            if let pp = projectPath?.trimmingCharacters(in: .whitespacesAndNewlines), !pp.isEmpty {
                let expanded = SecurityPolicy.expandAndNormalizePath(pp)
                let repoDir: String = {
                    if let range = expanded.range(of: "/.swarm/worktrees/") {
                        return String(expanded[..<range.lowerBound])
                    }
                    return expanded
                }()
                if !repoDir.isEmpty {
                    payload["projectPath"] = repoDir
                    payload["projectBasename"] = (repoDir as NSString).lastPathComponent
                }
            }
            guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []) else {
                completion(false, "json_encode_failed")
                return
            }

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: binPath)
            proc.arguments = ["--launch"]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            env["SWARM_STUCK_KEYCODES"] = AXHelper.stuckKeyCodesCSV()
            if ignoreKeyboardGuard { env["SWARM_IGNORE_KEYBOARD_GUARD"] = "1" }
            proc.environment = env

            let inPipe = Pipe()
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardInput = inPipe
            proc.standardOutput = outPipe
            proc.standardError = errPipe

            let sem = DispatchSemaphore(value: 0)
            proc.terminationHandler = { _ in sem.signal() }
            do {
                try proc.run()
            } catch {
                completion(false, error.localizedDescription)
                return
            }

            let ioLock = NSLock()
            var outData = Data()
            var errData = Data()
            let ioGroup = DispatchGroup()
            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = outPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock(); outData = d; ioLock.unlock(); ioGroup.leave()
            }
            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                let d = errPipe.fileHandleForReading.readDataToEndOfFile()
                ioLock.lock(); errData = d; ioLock.unlock(); ioGroup.leave()
            }
            do {
                try inPipe.fileHandleForWriting.write(contentsOf: data)
            } catch {}
            try? inPipe.fileHandleForWriting.close()

            if sem.wait(timeout: .now() + 60.0) == .timedOut {
                proc.terminate()
                _ = ioGroup.wait(timeout: .now() + 1.5)
                completion(false, "launcher_timeout")
                return
            }
            _ = ioGroup.wait(timeout: .now() + 2.0)
            ioLock.lock()
            let outStr = String(data: outData, encoding: .utf8) ?? ""
            let errStr = String(data: errData, encoding: .utf8) ?? ""
            ioLock.unlock()
            if let obj = try? JSONSerialization.jsonObject(with: Data(outStr.utf8)) as? [String: Any],
               let ok = obj["ok"] as? Bool {
                let msg = (obj["message"] as? String) ?? (obj["code"] as? String) ?? (ok ? "ok" : "failed")
                completion(ok, msg)
                return
            }
            completion(proc.terminationStatus == 0, AXHelper.normalizeText(!errStr.isEmpty ? errStr : outStr, maxLength: 160))
        }
    }
}
