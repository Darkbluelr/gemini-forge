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

    /// 直接读取 AXOutline 的完整 AXChildren（包含滚出可视区的已物化会话行）
    static func readOutlineEntries(
        outline: AXUIElement,
        scrollPosition: Double?,
        maxRows: Int = 64,
        skipRowBoxes: Set<AXElementBox>? = nil,
        isCancelled: () -> Bool = { false }
    ) -> [DeepSidebarEntry] {
        let selectedRows = Set(AXHelper.elementsAttr(outline, kAXSelectedRowsAttribute).map { AXElementBox(element: $0) })
        let rows = AXHelper.elementsAttr(outline, kAXChildrenAttribute)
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

    /// 采集侧边栏会话列表：
    /// - allowScroll=false：优先在最顶部 (0.0) 读取已物化会话（若 ensureStartAtTop=true 且当前滚动条不在顶部，先归顶到 0.0 再从上往下看）
    /// - allowScroll=true：严格从最顶部 (0.0) 起按约 0.6 屏重叠步进逐段下滚，绝不跳页；
    ///   - 若指定了 targetConversationId / targetTitle：命中目标即刻停滚并恢复原滚动位；未命中前绝不因当前页无蓝点而早停！
    ///   - 未指定目标时：一旦当前页后半页已无蓝点/进行中/红旗即刻早停并恢复原滚动位置
    static func collectAllEntries(
        in windows: [AXUIElement],
        fallbackEntries: [(info: SidebarConversationInfo, element: AXUIElement)],
        allowScroll: Bool,
        ensureStartAtTop: Bool = false,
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

        if !allowScroll {
            var effectivePos = origPos
            if ensureStartAtTop, let sb = scrollBar, let startPos = origPos, startPos > 0.02,
               !isCancelled(), !isUserInteracting() {
                if setScrollValue(sb, to: 0.0) {
                    usleep(150_000)
                    effectivePos = 0.0
                }
            }
            // 先按最顶部可视区与 AXOutline 自上而下读取，确保顶部最新会话始终排最前
            let visRes = readVisibleOutlineEntriesWithRowBoxes(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: effectivePos, isCancelled: isCancelled)
            merge(visRes.entries)
            merge(readOutlineEntries(outline: outline, scrollPosition: effectivePos, maxRows: hasTarget ? 120 : 64, skipRowBoxes: visRes.rowBoxes, isCancelled: isCancelled))
            if effectivePos == origPos {
                merge(fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: effectivePos) })
            }
            return (merged, scrollBar, origPos, nil)
        }

        // allowScroll=true：严格从顶部 (0.0) 开始，逐半屏/0.7屏温和下探，绝不跳页、绝不盲拉到底
        var stoppedEarlyAt: Double? = nil
        if let sb = scrollBar, let startPos = origPos {
            var didScroll = false
            var pos = 0.0
            if startPos > 0.02 {
                if setScrollValue(sb, to: 0.0) {
                    didScroll = true
                    usleep(150_000)
                }
            }

            let topVisRes = readVisibleOutlineEntriesWithRowBoxes(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: 0.0, isCancelled: isCancelled)
            let topVisible = topVisRes.entries
            let topAll = readOutlineEntries(outline: outline, scrollPosition: 0.0, maxRows: 120, skipRowBoxes: topVisRes.rowBoxes, isCancelled: isCancelled)
            merge(topVisible)
            merge(topAll)

            var step = computeSafeScrollStep(scrollBar: sb, visibleCount: topVisible.count, totalCount: topAll.count)
            var prevVisibleIds = Set(topVisible.map { $0.info.id })
            var staleSteps = 0

            if hasTarget && foundRequestedTarget() {
                stoppedEarlyAt = 0.0
            } else if !hasTarget && shouldStopScrollingDown(visibleEntries: topVisible) {
                stoppedEarlyAt = 0.0
            } else {
                var stepIndex = 0
                var retryCount = 0
                while pos < 0.99 && stepIndex < 18 {
                    if isCancelled() || isUserInteracting() { break }
                    let candidatePos = min(1.0, pos + step)
                    guard setScrollValue(sb, to: candidatePos) else { break }
                    didScroll = true
                    usleep(140_000)
                    if isCancelled() || isUserInteracting() { break }

                    let visRes = readVisibleOutlineEntriesWithRowBoxes(outline: outline, scrollAreaFrame: scrollAreaFrame, scrollPosition: candidatePos, isCancelled: isCancelled)
                    let vis = visRes.entries
                    let curVisIds = Set(vis.map { $0.info.id })

                    // 自适应重叠校验：若本步与上一页 0 重叠（说明超长列表导致一步滚过了超过 1 页），立刻将步进减半回退重采；
                    // 若本次已经恰好命中搜索目标则直接合并返回，否则消耗独立 retryCount（上限 6），不浪费 18 步主步数预算！
                    if !prevVisibleIds.isEmpty && !curVisIds.isEmpty && prevVisibleIds.isDisjoint(with: curVisIds) && step > 0.008 && retryCount < 6 {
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
                    _ = merge(readOutlineEntries(outline: outline, scrollPosition: pos, maxRows: 120, skipRowBoxes: visRes.rowBoxes, isCancelled: isCancelled))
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
            merge(readOutlineEntries(outline: outline, scrollPosition: origPos, maxRows: hasTarget ? 120 : 64, isCancelled: isCancelled))
            merge(fallbackEntries.map { DeepSidebarEntry(info: $0.info, element: $0.element, scrollPosition: origPos) })
        }

        return (merged, scrollBar, origPos, stoppedEarlyAt)
    }

    /// 激活指定侧边栏会话：若因滚出视口导致首次 AXPress 失败，自动滚至对应位置刷新句柄后再点
    static func activateEntry(
        _ entry: DeepSidebarEntry,
        scrollBar: AXUIElement?,
        windowsProvider: @escaping () -> [AXUIElement],
        findLiveSidebarButton: (String, String) -> AXUIElement?
    ) -> Bool {
        let winTitleProvider: () -> [String] = {
            windowsProvider().map { AXHelper.normalizeText(AXHelper.title($0)) }
        }
        if AXHelper.activateSidebarItem(entry.element, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
            return true
        }
        if let sb = scrollBar, let pos = entry.scrollPosition {
            _ = setScrollValue(sb, to: pos)
            usleep(160_000)
            let liveWins = windowsProvider()
            if let containers = findSidebarContainers(in: liveWins) {
                let fresh = readOutlineEntries(outline: containers.outline, scrollPosition: pos)
                if let hit = fresh.first(where: { $0.info.id == entry.info.id }),
                   AXHelper.activateSidebarItem(hit.element, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
                    return true
                }
            }
        }
        if let liveBtn = findLiveSidebarButton(entry.info.id, entry.info.title.lowercased()),
           AXHelper.activateSidebarItem(liveBtn, expectedTitle: entry.info.title, windowTitlesProvider: winTitleProvider) == .success {
            return true
        }
        return false
    }
}
