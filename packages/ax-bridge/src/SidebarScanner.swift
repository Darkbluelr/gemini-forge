import Foundation
import AppKit
import ApplicationServices

struct SidebarConversationInfo {
    let id: String
    let title: String
    let isFlagged: Bool
    let isError: Bool
    let isSelected: Bool
    let isInProgress: Bool
    let isReady: Bool
}

// ============================================================================
// MARK: - 侧边栏深扫与后台自动滚动查找器（突破屏幕可视区限制，支持蓝点定位）
// ============================================================================

struct DeepSidebarEntry {
    let info: SidebarConversationInfo
    let element: AXUIElement
    let scrollPosition: Double?
}

enum SwarmSidebarScanner {
    /// 快速验证某个 AXOutline 是否真的包含至少一个 `sidebar.conversation.*` 会话行（防设置/用量限额窗导航栏劫持）
    private static func outlineHasConversationRow(_ outline: AXUIElement) -> Bool {
        let visRows = AXHelper.elementsAttr(outline, kAXVisibleRowsAttribute)
        let rows = !visRows.isEmpty ? visRows : AXHelper.elementsAttr(outline, kAXChildrenAttribute)
        for row in rows.prefix(16) {
            let rowSnap = AXHelper.fastSidebarSnapshot(row)
            guard rowSnap.role == "AXRow" else { continue }
            var q: [(AXUIElement, Int)] = rowSnap.children.prefix(8).map { ($0, 1) }
            var hops = 0
            while let (cur, d) = q.popLast() {
                hops += 1
                if hops > 14 { break }
                let snap = AXHelper.fastSidebarSnapshot(cur)
                if DIRECT_BUTTON_ROLES.contains(snap.role) {
                    if snap.identifier.hasPrefix("sidebar.conversation.") {
                        return true
                    }
                    continue
                }
                if d < 4 {
                    for ch in snap.children.prefix(8) {
                        q.append((ch, d + 1))
                    }
                }
            }
        }
        return false
    }

    /// 查找侧边栏 AXScrollArea、AXOutline 及其垂直 AXScrollBar
    /// 始终跳过设置/用量限额等辅助窗口，并遍历所有窗口优先返回实际包含 `sidebar.conversation.*` 行的真侧边栏
    static func findSidebarContainers(in windows: [AXUIElement]) -> (scrollArea: AXUIElement?, outline: AXUIElement, scrollBar: AXUIElement?)? {
        var fallbackCandidate: (scrollArea: AXUIElement?, outline: AXUIElement, scrollBar: AXUIElement?)? = nil

        for win in windows {
            if AXHelper.isNonChatUtilityWindow(win) { continue }

            var stack: [(AXUIElement, Int)] = [(win, 0)]
            var visited = 0
            while let (node, depth) = stack.popLast() {
                visited += 1
                if visited > 450 { break }
                let snap = AXHelper.fastSidebarSnapshot(node)
                let role = snap.role
                if role == "AXScrollArea" {
                    let kids = snap.children
                    if let outline = kids.first(where: { AXHelper.role($0) == "AXOutline" }) {
                        let vBar = findVerticalScrollBar(in: kids)
                        if outlineHasConversationRow(outline) {
                            return (node, outline, vBar)
                        }
                        if fallbackCandidate == nil {
                            fallbackCandidate = (node, outline, vBar)
                        }
                    }
                    continue
                }
                if role == "AXOutline" {
                    if outlineHasConversationRow(node) {
                        return (nil, node, nil)
                    }
                    if fallbackCandidate == nil {
                        fallbackCandidate = (nil, node, nil)
                    }
                    continue
                }
                if role == "AXMenuBar" || role == "AXToolbar" || role == "AXScrollBar" || role == "AXTable" { continue }
                if depth < 8 {
                    for c in snap.children {
                        stack.append((c, depth + 1))
                    }
                }
            }
        }
        return fallbackCandidate
    }

    private static func findVerticalScrollBar(in scrollAreaChildren: [AXUIElement]) -> AXUIElement? {
        for child in scrollAreaChildren where AXHelper.role(child) == "AXScrollBar" {
            let orient = AXHelper.stringAttr(child, kAXOrientationAttribute) ?? ""
            if orient == (kAXVerticalOrientationValue as String) || orient.lowercased().contains("vertical") {
                return child
            }
            if let f = AXHelper.frame(child), f.height > f.width {
                return child
            }
        }
        return nil
    }

    /// 根据滚动条滑块占轨道比例计算保守初始步进（约 0.60 屏，限制在 1.5%~10%，保证相邻两步重叠绝不跳页）
    static func computeSafeScrollStep(scrollBar: AXUIElement?, visibleCount: Int, totalCount: Int) -> Double {
        if let sb = scrollBar, let barFrame = AXHelper.frame(sb), barFrame.height > 20 {
            let kids = AXHelper.elementsAttr(sb, kAXChildrenAttribute)
            if let thumb = kids.first(where: { AXHelper.role($0) == "AXValueIndicator" }),
               let thumbFrame = AXHelper.frame(thumb), thumbFrame.height > 4 {
                let ratio = Double(thumbFrame.height / barFrame.height)
                if ratio > 0.01 && ratio < 0.98 {
                    return max(0.015, min(0.10, ratio * 0.60))
                }
            }
        }
        if totalCount > 0 && visibleCount > 0 && totalCount > visibleCount {
            let ratio = Double(visibleCount) / Double(totalCount)
            return max(0.015, min(0.10, ratio * 0.60))
        }
        return 0.05
    }

    /// 早停判定：当当前可见页后半页已完全没有蓝点（准备就绪）、进行中或红旗会话时，说明已过活跃区，立刻停止继续往下滚
    static func shouldStopScrollingDown(visibleEntries: [DeepSidebarEntry]) -> Bool {
        guard visibleEntries.count >= 4 else { return false }
        let halfStart = visibleEntries.count / 2
        let bottomHalf = visibleEntries[halfStart...]
        let hasActiveOrBlueInBottomHalf = bottomHalf.contains { e in
            e.info.isReady || e.info.isInProgress || e.info.isFlagged
        }
        return !hasActiveOrBlueInBottomHalf
    }

    static func currentScrollValue(_ scrollBar: AXUIElement?) -> Double? {
        guard let sb = scrollBar else { return nil }
        return (AXHelper.copyAttribute(sb, kAXValueAttribute) as? NSNumber)?.doubleValue
    }

    @discardableResult
    static func setScrollValue(_ scrollBar: AXUIElement?, to value: Double) -> Bool {
        guard let sb = scrollBar else { return false }
        let clamped = max(0.0, min(1.0, value))
        return AXUIElementSetAttributeValue(sb, kAXValueAttribute as CFString, NSNumber(value: clamped)) == .success
    }

    private static func extractEntriesFromRows(
        _ rows: [AXUIElement],
        selectedRows: Set<AXElementBox>,
        scrollPosition: Double?,
        clipToFrame: CGRect? = nil,
        maxRows: Int = 120,
        skipRowBoxes: Set<AXElementBox>? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [DeepSidebarEntry] {
        var result: [DeepSidebarEntry] = []
        var seen = Set<String>()

        for row in rows.prefix(maxRows) {
            if isCancelled() { break }
            let rowBox = AXElementBox(element: row)
            if skipRowBoxes?.contains(rowBox) == true { continue }

            let rowSnap = AXHelper.fastSidebarSnapshot(row)
            guard rowSnap.role == "AXRow" else { continue }
            if let clip = clipToFrame, let rf = AXHelper.frame(row) {
                if !rf.intersects(clip) { continue }
            }
            let rowSelected = selectedRows.contains(rowBox) ||
                (selectedRows.isEmpty && AXHelper.boolAttr(row, kAXSelectedAttribute) == true)

            // 展开 AXRow -> AXCell -> AXButton(sidebar.conversation.*)（单次批量 IPC 替代逐属性 5 次 IPC）
            var q: [(AXUIElement, Int)] = rowSnap.children.prefix(8).map { ($0, 1) }
            var hops = 0
            while let (cur, d) = q.popLast() {
                hops += 1
                if hops > 16 { break }
                let snap = AXHelper.fastSidebarSnapshot(cur)
                if DIRECT_BUTTON_ROLES.contains(snap.role) {
                    let cid = snap.identifier
                    if cid.hasPrefix("sidebar.conversation."), !seen.contains(cid) {
                        if let parsed = AXHelper.parseSidebarConversation(identifier: cid, description: snap.desc, title: snap.title) {
                            seen.insert(cid)
                            let rawDescLow = snap.desc.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                            let isSel = rowSelected ||
                                rawDescLow.hasPrefix("selected:") ||
                                rawDescLow.hasPrefix("已选中") ||
                                rawDescLow.hasPrefix("已选择")
                            let info = SidebarConversationInfo(
                                id: cid,
                                title: parsed.title,
                                isFlagged: parsed.isFlagged,
                                isError: parsed.isError,
                                isSelected: isSel,
                                isInProgress: parsed.isInProgress,
                                isReady: parsed.isReady
                            )
                            result.append(DeepSidebarEntry(info: info, element: cur, scrollPosition: scrollPosition))
                        }
                    }
                    continue
                }
                if d < 4 {
                    for ch in snap.children.prefix(8) {
                        q.append((ch, d + 1))
                    }
                }
            }
        }
        return result
    }

    /// 非滚动读取 AXOutline 全部已索引行（优先 kAXRowsAttribute，无需拖动 AXScrollBar 即可覆盖屏幕外 60-120 个会话）
    static func readOutlineRowsNonScrolling(
        outline: AXUIElement,
        scrollPosition: Double?,
        maxRows: Int = 120,
        skipRowBoxes: Set<AXElementBox>? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [DeepSidebarEntry] {
        let selectedRows = Set(AXHelper.elementsAttr(outline, kAXSelectedRowsAttribute).map { AXElementBox(element: $0) })
        let axRows = AXHelper.elementsAttr(outline, kAXRowsAttribute)
        let rows = !axRows.isEmpty ? axRows : AXHelper.elementsAttr(outline, kAXChildrenAttribute)
        return extractEntriesFromRows(
            rows,
            selectedRows: selectedRows,
            scrollPosition: scrollPosition,
            clipToFrame: nil,
            maxRows: maxRows,
            skipRowBoxes: skipRowBoxes,
            isCancelled: isCancelled
        )
    }

    /// 读取 AXOutline 的会话行（preferVisibleRowsOnly=true 时优先 kAXVisibleRowsAttribute，避免触发 SwiftUI List 离屏物化导致侧边栏抖动）
    static func readOutlineEntries(
        outline: AXUIElement,
        scrollPosition: Double?,
        maxRows: Int = 64,
        skipRowBoxes: Set<AXElementBox>? = nil,
        preferVisibleRowsOnly: Bool = false,
        isCancelled: () -> Bool = { false }
    ) -> [DeepSidebarEntry] {
        if !preferVisibleRowsOnly {
            return readOutlineRowsNonScrolling(
                outline: outline,
                scrollPosition: scrollPosition,
                maxRows: maxRows,
                skipRowBoxes: skipRowBoxes,
                isCancelled: isCancelled
            )
        }
        let selectedRows = Set(AXHelper.elementsAttr(outline, kAXSelectedRowsAttribute).map { AXElementBox(element: $0) })
        let rows = AXHelper.outlineRowsPreferVisible(outline).rows
        return extractEntriesFromRows(
            rows,
            selectedRows: selectedRows,
            scrollPosition: scrollPosition,
            clipToFrame: nil,
            maxRows: maxRows,
            skipRowBoxes: skipRowBoxes,
            isCancelled: isCancelled
        )
    }

    /// 仅读取当前侧边栏可视视口内的会话行（自上而下顺序，用于判断当前页后半页是否还有蓝点）
    static func readVisibleOutlineEntries(
        outline: AXUIElement,
        scrollAreaFrame: CGRect?,
        scrollPosition: Double?,
        isCancelled: () -> Bool = { false }
    ) -> [DeepSidebarEntry] {
        return readVisibleOutlineEntriesWithRowBoxes(
            outline: outline,
            scrollAreaFrame: scrollAreaFrame,
            scrollPosition: scrollPosition,
            isCancelled: isCancelled
        ).entries
    }

    private static func readVisibleOutlineEntriesWithRowBoxes(
        outline: AXUIElement,
        scrollAreaFrame: CGRect?,
        scrollPosition: Double?,
        isCancelled: () -> Bool = { false }
    ) -> (entries: [DeepSidebarEntry], rowBoxes: Set<AXElementBox>) {
        let selectedRows = Set(AXHelper.elementsAttr(outline, kAXSelectedRowsAttribute).map { AXElementBox(element: $0) })
        let visRows = AXHelper.elementsAttr(outline, kAXVisibleRowsAttribute)
        if !visRows.isEmpty {
            let sliced = Array(visRows.prefix(40))
            let entries = extractEntriesFromRows(
                sliced,
                selectedRows: selectedRows,
                scrollPosition: scrollPosition,
                clipToFrame: scrollAreaFrame,
                maxRows: 40,
                isCancelled: isCancelled
            )
            if !entries.isEmpty {
                return (entries, Set(sliced.map { AXElementBox(element: $0) }))
            }
        }
        let allRows = Array(AXHelper.elementsAttr(outline, kAXChildrenAttribute).prefix(64))
        let entries = extractEntriesFromRows(
            allRows,
            selectedRows: selectedRows,
            scrollPosition: scrollPosition,
            clipToFrame: scrollAreaFrame,
            maxRows: 64,
            isCancelled: isCancelled
        )
        return (entries, Set(allRows.map { AXElementBox(element: $0) }))
    }

    private static func matchesTargetEntry(
        _ entry: DeepSidebarEntry,
        targetId: String,
        targetTitleLower: String
    ) -> Bool {
        if !targetId.isEmpty {
            if entry.info.id == targetId || entry.info.id == "sidebar.conversation.\(targetId)" {
                return true
            }
            return false
        }
        guard !targetTitleLower.isEmpty else { return false }
        let entryLow = entry.info.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !entryLow.isEmpty else { return false }
        return entryLow == targetTitleLower || entryLow.hasPrefix(targetTitleLower) || targetTitleLower.hasPrefix(entryLow)
    }

    /// 采集侧边栏会话列表（零乱滚原则）：
    /// - allowScroll=false：仅读取当前可视视口内的会话行（kAXVisibleRowsAttribute），绝不拖动 AXScrollBar。
    /// - allowScroll=true：优先通过非滚动 `kAXRowsAttribute` 直接读取全部已索引行（最多 120 行，0 次 AXScrollBar 拖动）；
    ///   仅当 `allowProgrammaticScroll=true` 且 `kAXRowsAttribute` 确实未暴露离屏行（如虚拟化列表）且用户完全空闲时，才执行有界温和滚扫并恢复原位。
    static func collectAllEntries(
        in windows: [AXUIElement],
        fallbackEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        allowScroll: Bool,
        ensureStartAtTop: Bool = false,
        allowProgrammaticScroll: Bool = false,
        targetConversationId: String? = nil,
        targetTitle: String? = nil,
        isCancelled: () -> Bool,
        isUserInteracting: () -> Bool
    ) -> (entries: [DeepSidebarEntry], scrollBar: AXUIElement?, originalScrollPos: Double?, stoppedEarlyAt: Double?) {
        guard let containers = findSidebarContainers(in: windows) else {
            let wrapped = fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: nil) }
            return (wrapped, nil, nil, nil)
        }

        let outline = containers.outline
        let scrollBar = containers.scrollBar
        let scrollAreaFrame = containers.scrollArea.flatMap { AXHelper.frame($0) }
        let origPos = currentScrollValue(scrollBar)

        let cleanTargetId = (targetConversationId ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTargetTitle = (targetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasTarget = !cleanTargetId.isEmpty || !cleanTargetTitle.isEmpty

        var merged: [DeepSidebarEntry] = []
        var indexById: [String: Int] = [:]

        @discardableResult
        func merge(_ batch: [DeepSidebarEntry]) -> Int {
            var added = 0
            for item in batch {
                if let existingIdx = indexById[item.info.id] {
                    merged[existingIdx] = item
                } else {
                    indexById[item.info.id] = merged.count
                    merged.append(item)
                    added += 1
                }
            }
            return added
        }

        func foundRequestedTarget() -> Bool {
            guard hasTarget else { return false }
            return merged.contains { matchesTargetEntry($0, targetId: cleanTargetId, targetTitleLower: cleanTargetTitle) }
        }

        // 无滚动模式：始终仅读当前可视行（绝不再强行归顶到 0.0 抢用户的滚动位置）
        if !allowScroll {
            let visRes = readVisibleOutlineEntriesWithRowBoxes(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: origPos, isCancelled: isCancelled)
            merge(visRes.entries)
            if visRes.entries.isEmpty || (hasTarget && !foundRequestedTarget()) {
                merge(readOutlineRowsNonScrolling(outline: outline, scrollPosition: origPos, maxRows: hasTarget ? 120 : 64, skipRowBoxes: visRes.rowBoxes, isCancelled: isCancelled))
            }
            merge(fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: origPos) })
            return (merged, scrollBar, origPos, nil)
        }

        // allowScroll=true 优先路径：零滚动直读 AXVisibleRows + kAXRowsAttribute（实测原生 Gemini AXOutline 已直接暴露全量 70~120 行）
        let nonScrollVis = readVisibleOutlineEntriesWithRowBoxes(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: origPos, isCancelled: isCancelled)
        merge(nonScrollVis.entries)
        let nonScrollAll = readOutlineRowsNonScrolling(outline: outline, scrollPosition: origPos, maxRows: 120, skipRowBoxes: nonScrollVis.rowBoxes, isCancelled: isCancelled)
        merge(nonScrollAll)
        if hasTarget && foundRequestedTarget() {
            return (merged, scrollBar, origPos, origPos)
        }
        // 若 kAXRowsAttribute 已读出屏幕外离屏行，或未显式授权拖动滚动条，立刻零滚动返回（根治左边栏乱滚！）
        let exposedOffscreenViaAXRows = !nonScrollAll.isEmpty
        if exposedOffscreenViaAXRows || !allowProgrammaticScroll || isCancelled() || isUserInteracting() {
            return (merged, scrollBar, origPos, origPos)
        }

        // 极端回退（仅当控件完全不暴露离屏 AXRows 且显式开启 allowProgrammaticScroll 且用户空闲）：有界温和滚扫（最多 6 步）并必恢复原位
        var stoppedEarlyAt: Double? = nil
        if let sb = scrollBar, let startPos = origPos {
            var didScroll = false
            var pos = 0.0
            if ensureStartAtTop && startPos > 0.02 && !isCancelled() && !isUserInteracting() {
                if setScrollValue(sb, to: 0.0) {
                    didScroll = true
                    usleep(150_000)
                }
            } else {
                pos = startPos
            }

            var step = computeSafeScrollStep(scrollBar: sb, visibleCount: nonScrollVis.entries.count, totalCount: merged.count)
            var prevVisibleIds = Set(nonScrollVis.entries.map { $0.info.id })
            var staleSteps = 0

            if hasTarget && foundRequestedTarget() {
                stoppedEarlyAt = pos
            } else if !hasTarget && shouldStopScrollingDown(visibleEntries: nonScrollVis.entries) {
                stoppedEarlyAt = pos
            } else {
                var stepIndex = 0
                var retryCount = 0
                while pos < 0.99 && stepIndex < 6 {
                    if isCancelled() || isUserInteracting() { break }
                    let candidatePos = min(1.0, pos + step)
                    guard setScrollValue(sb, to: candidatePos) else { break }
                    didScroll = true
                    usleep(140_000)
                    if isCancelled() || isUserInteracting() { break }

                    let visRes = readVisibleOutlineEntriesWithRowBoxes(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: candidatePos, isCancelled: isCancelled)
                    let vis = visRes.entries
                    let curVisIds = Set(vis.map { $0.info.id })

                    if !prevVisibleIds.isEmpty && !curVisIds.isEmpty && prevVisibleIds.isDisjoint(with: curVisIds) && step > 0.008 && retryCount < 4 {
                        if hasTarget && vis.contains(where: { matchesTargetEntry($0, targetId: cleanTargetId, targetTitleLower: cleanTargetTitle) }) {
                            _ = merge(vis)
                            stoppedEarlyAt = candidatePos
                            break
                        }
                        retryCount += 1
                        step = max(0.008, step * 0.5)
                        continue
                    }

                    stepIndex += 1
                    pos = candidatePos
                    let movedView = (curVisIds != prevVisibleIds)
                    prevVisibleIds = curVisIds
                    _ = merge(vis)
                    if !movedView {
                        staleSteps += 1
                    } else {
                        staleSteps = 0
                    }

                    if hasTarget {
                        if foundRequestedTarget() {
                            stoppedEarlyAt = pos
                            break
                        }
                    } else if shouldStopScrollingDown(visibleEntries: vis) {
                        stoppedEarlyAt = pos
                        break
                    }
                    if staleSteps >= 2 {
                        stoppedEarlyAt = pos
                        break
                    }
                }
            }

            if didScroll {
                _ = setScrollValue(sb, to: startPos)
            }
        } else {
            merge(fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: origPos) })
        }

        return (merged, scrollBar, origPos, stoppedEarlyAt)
    }

    /// 激活指定侧边栏会话：优先直接对 AXRows 句柄执行 AXPress，其次刷新非滚动句柄重试；绝不无故拖动侧边栏滚动条
    static func activateEntry(
        _ entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        allowProgrammaticScroll: Bool = false,
        windowsProvider: @escaping () -> [AXUIElement],
        findLiveSidebarButton: (String, String) -> AXUIElement?
    ) -> Bool {
        let winTitleProvider: () -> [String] = {
            windowsProvider().map { AXHelper.normalizeText(AXHelper.title($0)) }
        }
        if AXHelper.activateSidebarItem(entry.element, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
            return true
        }
        if let liveBtn = findLiveSidebarButton(entry.info.id, entry.info.title.lowercased()),
           AXHelper.activateSidebarItem(liveBtn, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
            return true
        }
        if allowProgrammaticScroll, let sb = scrollBar, let pos = entry.scrollPosition {
            let origPos = currentScrollValue(sb)
            _ = setScrollValue(sb, to: pos)
            usleep(160_000)
            let liveWins = windowsProvider()
            var activated = false
            if let containers = findSidebarContainers(in: liveWins) {
                let fresh = readOutlineEntries(outline: containers.outline, scrollPosition: pos, preferVisibleRowsOnly: true)
                if let hit = fresh.first(where: { $0.info.id == entry.info.id }),
                   AXHelper.activateSidebarItem(hit.element, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
                    activated = true
                }
            }
            if !activated, let orig = origPos {
                _ = setScrollValue(sb, to: orig)
            }
            if activated { return true }
        }
        return false
    }
}
