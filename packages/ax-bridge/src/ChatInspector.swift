import Foundation
import AppKit
import ApplicationServices

// ============================================================================
// MARK: - 第二级：Gemini 后台对话正文读取与安全续发器（零剪贴板 / 零抢焦点）
// ============================================================================

struct GeminiChatTurnSnapshot {
    let isStreaming: Bool
    let composerTextArea: AXUIElement?
    let composerDraftEmpty: Bool
    let sendButton: AXUIElement?
    let lastUserMessage: String
    let lastAssistantReply: String
    let errorBanner: String?
}

enum SwarmChatInspector {
    struct ComposerCandidate {
        let element: AXUIElement
        let placeholder: String
        let desc: String
        let help: String
        let score: Int
        let draftEmpty: Bool
    }

    private struct RawComposerCandidate {
        let element: AXUIElement
        let placeholder: String
        let desc: String
        let help: String
        let baseScore: Int
    }

    private struct WindowChromeScan {
        let isStreaming: Bool
        let stopButton: AXUIElement?
        let sendButton: AXUIElement?
        let composer: ComposerCandidate?
        let errorBanner: String?
        let tables: [AXUIElement]
        let directRows: [AXUIElement]
    }

    private static let composerPrunedRoles: Set<String> = [
        "AXOutline", "AXScrollBar", "AXMenuBar", "AXToolbar", "AXSplitter", "AXColumn"
    ]

    private static let composerPromptHints: [String] = [
        "接下来做什么", "描述任务", "问问", "向 gemini", "输入消息", "发送消息", "问点什么",
        "what's next", "what would you like", "describe a task", "describe",
        "ask gemini", "ask anything", "ask ", "message", "send", "prompt", "type a message"
    ]

    private static let nonComposerFieldHints: [String] = [
        "添加其他回答", "add something else", "add another response", "add another answer",
        "你的回答", "your answer",
        "搜索对话", "search chats", "search conversations", "重命名", "rename"
    ]

    /// 选择需要扫描的窗口列表：提供 preferredWindow 时仅优先扫描该窗口；未提供时遍历全部非设置/限额窗口
    private static func resolveCandidateWindows(
        in windows: [AXUIElement],
        preferredWindow: AXUIElement?
    ) -> [AXUIElement] {
        if let pref = preferredWindow {
            return AXHelper.isNonChatUtilityWindow(pref) ? [] : [pref]
        }
        return windows.filter { !AXHelper.isNonChatUtilityWindow($0) }
    }

    /// 收集某节点向上最多 maxHops 层的祖先集合（用于判断 Composer 与 send/stop 按钮是否同属一个输入区容器）
    private static func ancestorSet(of element: AXUIElement, maxHops: Int) -> Set<AXElementBox> {
        var set = Set<AXElementBox>()
        var cur: AXUIElement? = AXHelper.elementAttr(element, kAXParentAttribute)
        var hops = 0
        while let p = cur, hops < maxHops {
            let role = AXHelper.role(p)
            if role == "AXWindow" || role == "AXApplication" || role == "AXSplitGroup" { break }
            set.insert(AXElementBox(element: p))
            cur = AXHelper.elementAttr(p, kAXParentAttribute)
            hops += 1
        }
        return set
    }

    /// 评估单个 AXTextArea 是否是合法的底部主聊天 Composer，并计算优先级评分
    private static func evaluateComposerCandidate(
        node: AXUIElement,
        snap: NodeSnapshot
    ) -> RawComposerCandidate? {
        var settable: DarwinBoolean = false
        let settableErr = AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable)
        let confirmedSettable: Bool
        if settableErr == .success {
            guard settable.boolValue else { return nil }
            confirmedSettable = true
        } else if settableErr == .attributeUnsupported || settableErr == .invalidUIElement || settableErr == .apiDisabled {
            return nil
        } else {
            // 瞬态 AXError（如 .cannotComplete）：不静默丢弃真实 Composer，回退检查 AXEnabled 与非只读启发式
            guard snap.enabled, AXHelper.boolAttr(node, "AXReadOnly") != true else { return nil }
            confirmedSettable = false
        }

        // 检查最多 4 层祖先：绝不把消息行内编辑框、表格内文本框、弹窗/Sheet/澄清提问卡片输入框当成主 Composer
        var parentPlaceholder = ""
        var parentDesc = ""
        var parentHelp = ""
        var curParent: AXUIElement? = AXHelper.elementAttr(node, kAXParentAttribute)
        var hops = 0
        while let p = curParent, hops < 4 {
            let pr = AXHelper.role(p)
            let psr = AXHelper.subrole(p)
            let pd = AXHelper.desc(p)
            let pt = AXHelper.title(p)
            if pr == "AXRow" || psr == "AXTableRow" || pr == "AXTable" ||
               pr == "AXSheet" || pr == "AXPopover" ||
               AXHelper.isElicitationCardContainerLabel(desc: pd, title: pt) {
                return nil
            }
            if hops == 0 && (pr == "AXScrollArea" || pr == "AXGroup") {
                parentPlaceholder = AXHelper.placeholderValue(p).trimmingCharacters(in: .whitespacesAndNewlines)
                parentDesc = pd.trimmingCharacters(in: .whitespacesAndNewlines)
                parentHelp = AXHelper.help(p).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if pr == "AXWindow" || pr == "AXSplitGroup" || pr == "AXApplication" { break }
            curParent = AXHelper.elementAttr(p, kAXParentAttribute)
            hops += 1
        }

        var placeholder = AXHelper.placeholderValue(node).trimmingCharacters(in: .whitespacesAndNewlines)
        var desc = snap.desc.trimmingCharacters(in: .whitespacesAndNewlines)
        var help = AXHelper.help(node).trimmingCharacters(in: .whitespacesAndNewlines)
        if placeholder.isEmpty { placeholder = parentPlaceholder }
        if desc.isEmpty { desc = parentDesc }
        if help.isEmpty { help = parentHelp }

        let metaLow = "\(placeholder) \(desc) \(help)".lowercased()
        if nonComposerFieldHints.contains(where: { metaLow.contains($0) }) {
            return nil
        }

        let frame = AXHelper.frame(node)
        if let f = frame, (f.width < 40 || f.height < 12) {
            return nil
        }

        let hasMeta = !placeholder.isEmpty || !desc.isEmpty || !help.isEmpty
        if !hasMeta {
            // 无任何提示文案时，仅在明确 settable 且具备正常输入区宽度时兜底接受（低分）
            guard confirmedSettable, let f = frame, f.width >= 160 else { return nil }
        }

        var score = confirmedSettable ? 40 : 10
        if composerPromptHints.contains(where: { metaLow.contains($0) }) {
            score += 120
        } else if hasMeta {
            score += 25
        }
        if let f = frame {
            // macOS AX 坐标系 Y 轴向下递增：底部主输入框 Y 最大、宽度最宽
            score += Int(max(0, min(f.maxY, 2400)) / 10)
            score += Int(max(0, min(f.width, 1600)) / 20)
        }

        return RawComposerCandidate(
            element: node,
            placeholder: placeholder,
            desc: desc,
            help: help,
            baseScore: score
        )
    }

    /// 针对单个窗口执行 Composer 优先轻量扫描（跳过 AXTable/AXRow 内部与侧边栏，单节点仅 1 次批量 IPC）
    private static func scanWindowChromeAndComposer(
        _ win: AXUIElement,
        deadline: Date,
        maxNodes: Int,
        collectTablesAndBanners: Bool
    ) -> WindowChromeScan {
        var isStreaming = false
        var stopButton: AXUIElement? = nil
        var sendButton: AXUIElement? = nil
        var errorBanner: String? = nil
        var tables: [AXUIElement] = []
        var directRows: [AXUIElement] = []
        var candidates: [RawComposerCandidate] = []

        var stack: [(AXUIElement, Int)] = [(win, 0)]
        var visited = 0

        while let (node, depth) = stack.popLast() {
            visited += 1
            if visited > maxNodes || (visited % 8 == 0 && Date() >= deadline) { break }

            let snap = AXHelper.fastChatInspectSnapshot(node)
            let role = snap.role
            let id = snap.identifier

            if composerPrunedRoles.contains(role) { continue }
            if AXHelper.isElicitationCardContainerLabel(desc: snap.desc, title: "") { continue }

            if role == "AXButton" {
                if id == "stop_button" {
                    isStreaming = true
                    stopButton = node
                } else if id == "send_button" {
                    sendButton = node
                }
                continue
            }

            if role == "AXTable" {
                if collectTablesAndBanners {
                    tables.append(node)
                }
                continue
            }

            if role == "AXRow" && snap.subrole == "AXTableRow" {
                if collectTablesAndBanners {
                    directRows.append(node)
                }
                continue
            }

            if role == "AXTextArea" {
                if let cand = evaluateComposerCandidate(node: node, snap: snap) {
                    candidates.append(cand)
                }
                continue
            }

            if collectTablesAndBanners && role == "AXStaticText" && errorBanner == nil {
                let val = AXHelper.valueText(node)
                let candidate = !val.isEmpty ? val : snap.desc
                if !candidate.isEmpty && AXHelper.isChatErrorBanner(candidate) {
                    errorBanner = AXHelper.normalizeText(candidate, maxLength: 140)
                }
            }

            if depth < 16 {
                let kids = snap.children
                let selected: [AXUIElement]
                if kids.count <= 48 {
                    selected = kids
                } else {
                    // 保留头部前 32（确保 children[0] Composer 永不被截断）+ 尾部后 16（保留底部容器/消息列表）
                    var combined: [AXUIElement] = []
                    combined.reserveCapacity(48)
                    combined.append(contentsOf: kids.prefix(32))
                    combined.append(contentsOf: kids.suffix(16))
                    selected = combined
                }
                // 倒序入栈使 children[0] 最先弹出，彻底消除 LIFO 对 Composer 的饥饿
                for child in selected.reversed() {
                    stack.append((child, depth + 1))
                }
            }
        }

        var bestComposer: ComposerCandidate? = nil
        if !candidates.isEmpty {
            var controlAncestors = Set<AXElementBox>()
            if let sb = sendButton {
                controlAncestors.formUnion(ancestorSet(of: sb, maxHops: 4))
            }
            if let stop = stopButton {
                controlAncestors.formUnion(ancestorSet(of: stop, maxHops: 4))
            }

            var bestRaw: RawComposerCandidate? = nil
            var bestScore = Int.min
            for c in candidates {
                var total = c.baseScore
                if !controlAncestors.isEmpty {
                    let candAnc = ancestorSet(of: c.element, maxHops: 4)
                    if !candAnc.isDisjoint(with: controlAncestors) {
                        total += 80
                    }
                }
                if total > bestScore {
                    bestScore = total
                    bestRaw = c
                }
            }
            if let winner = bestRaw {
                let rawVal = AXHelper.valueText(winner.element)
                let draftEmpty = AXHelper.isComposerValueEmpty(
                    rawVal,
                    placeholder: winner.placeholder,
                    desc: winner.desc
                )
                bestComposer = ComposerCandidate(
                    element: winner.element,
                    placeholder: winner.placeholder,
                    desc: winner.desc,
                    help: winner.help,
                    score: bestScore,
                    draftEmpty: draftEmpty
                )
            }
        }

        return WindowChromeScan(
            isStreaming: isStreaming,
            stopButton: stopButton,
            sendButton: sendButton,
            composer: bestComposer,
            errorBanner: errorBanner,
            tables: tables,
            directRows: directRows
        )
    }

    /// 供 AXInputGuard.hasUnsentComposerDraft 复用的 Composer 快速定位器（确保草稿判定与 inspectActiveChat 100% 一致）
    static func findBestComposer(
        in windows: [AXUIElement],
        preferredWindow: AXUIElement? = nil,
        budget: TimeInterval = 0.35,
        maxNodes: Int = 320
    ) -> ComposerCandidate? {
        let targetWindows = resolveCandidateWindows(in: windows, preferredWindow: preferredWindow)
        guard !targetWindows.isEmpty else { return nil }
        let deadline = Date().addingTimeInterval(max(0.05, budget))
        for win in targetWindows {
            if Date() >= deadline { break }
            let scan = scanWindowChromeAndComposer(
                win,
                deadline: deadline,
                maxNodes: maxNodes,
                collectTablesAndBanners: false
            )
            if let comp = scan.composer {
                return comp
            }
        }
        return nil
    }

    /// 按与 Composer 水平列对齐程度筛选主聊天区 AXTable，排除左侧边栏与右侧「已改文件/Artifacts」抽屉表
    static func selectPrimaryChatTables(
        tables: [(index: Int, frame: CGRect?)],
        composerFrame: CGRect?
    ) -> [Int] {
        guard !tables.isEmpty else { return [] }
        if let cf = composerFrame, cf.width >= 80 {
            var aligned: [(index: Int, overlapRatio: CGFloat, width: CGFloat)] = []
            for item in tables {
                guard let tf = item.frame, tf.width >= 80, tf.height >= 40 else { continue }
                // 排除完全位于输入框右侧（文件抽屉）或左侧（对话侧边栏）的表
                if tf.minX >= cf.maxX - 16 || tf.maxX <= cf.minX + 16 { continue }
                // 主聊天表应位于输入框上方或与输入区垂直相交
                if tf.minY > cf.maxY + 60 { continue }
                let overlapX = max(0, min(tf.maxX, cf.maxX) - max(tf.minX, cf.minX))
                let denom = max(1, min(tf.width, cf.width))
                let ratio = overlapX / denom
                if ratio >= 0.45 {
                    aligned.append((item.index, ratio, tf.width))
                }
            }
            if !aligned.isEmpty {
                return aligned
                    .sorted { lhs, rhs in
                        if abs(lhs.overlapRatio - rhs.overlapRatio) > 0.08 {
                            return lhs.overlapRatio > rhs.overlapRatio
                        }
                        if abs(lhs.width - rhs.width) > 24 {
                            return lhs.width > rhs.width
                        }
                        return lhs.index > rhs.index
                    }
                    .map { $0.index }
            }
        }
        // 无可用几何信息时的兼容回退：维持原倒序
        return tables.map { $0.index }.reversed()
    }

    /// 兜底识别右侧「已改文件」抽屉行（仅由文件名、日期时间戳或 +/- 变更计数构成，避免污染 last_assistant_reply）
    static func isSideDrawerFileListRow(_ text: String) -> Bool {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }

        let filenameRe = try? NSRegularExpression(
            pattern: #"^[A-Za-z0-9_.\-/]{1,96}\.[A-Za-z0-9]{1,8}$"#,
            options: []
        )
        let timeRe = try? NSRegularExpression(
            pattern: #"^(\d{1,2}月\d{1,2}日(\s*(上午|下午|凌晨|中午)?\d{1,2}:\d{2})?|(今天|昨天|前天)\s*\d{1,2}:\d{2}|(上午|下午)?\d{1,2}:\d{2}|刚刚|\d+\s*(秒|分钟|小时)前|(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)\s+\d{1,2}.*|\d+[smhd]\s+ago|just now|yesterday|today)$"#,
            options: [.caseInsensitive]
        )
        let badgeRe = try? NSRegularExpression(
            pattern: #"^([+\-]\d+(\s+[+\-]\d+)?|已修改|已新增|已删除|新建|Modified|Added|Deleted|Created|Updated)$"#,
            options: [.caseInsensitive]
        )

        var hasFilename = false
        for line in lines {
            let range = NSRange(line.startIndex..<line.endIndex, in: line)
            if let fn = filenameRe, fn.firstMatch(in: line, options: [], range: range) != nil {
                hasFilename = true
                continue
            }
            if let tm = timeRe, tm.firstMatch(in: line, options: [], range: range) != nil {
                continue
            }
            if let bg = badgeRe, bg.firstMatch(in: line, options: [], range: range) != nil {
                continue
            }
            return false
        }
        return hasFilename
    }

    /// 从 AXTable 尾部自底向上提取最近的消息行（AXTableRow）
    private static func collectBottomMessageRows(
        from tables: [AXUIElement],
        directRows: [AXUIElement],
        composerFrame: CGRect?,
        deadline: Date
    ) -> [AXUIElement] {
        var rows: [AXUIElement] = []
        var seen = Set<AXElementBox>()

        func appendRow(_ r: AXUIElement) {
            let box = AXElementBox(element: r)
            if !seen.contains(box) {
                seen.insert(box)
                rows.append(r)
            }
        }

        let indexedTables: [(index: Int, frame: CGRect?)] = tables.enumerated().map { idx, tbl in
            (index: idx, frame: composerFrame != nil ? AXHelper.frame(tbl) : nil)
        }
        let orderedTableIndices = selectPrimaryChatTables(tables: indexedTables, composerFrame: composerFrame)

        for idx in orderedTableIndices {
            let table = tables[idx]
            if Date() >= deadline || rows.count >= 16 { break }
            let kids = AXHelper.elementsAttr(table, kAXChildrenAttribute)
            for child in kids.suffix(24).reversed() {
                if Date() >= deadline || rows.count >= 16 { break }
                let snap = AXHelper.fastChatInspectSnapshot(child)
                if snap.role == "AXRow" && (snap.subrole == "AXTableRow" || snap.subrole.isEmpty) {
                    appendRow(child)
                    continue
                }
                if snap.role == "AXColumn" || snap.role == "AXScrollBar" { continue }
                // 若行被包装在容器内，做极小范围尾部下探
                if !snap.children.isEmpty {
                    var subStack: [(AXUIElement, Int)] = snap.children.suffix(12).map { ($0, 1) }
                    var subVisited = 0
                    while let (sub, d) = subStack.popLast() {
                        subVisited += 1
                        if subVisited > 32 || Date() >= deadline || rows.count >= 16 { break }
                        let s = AXHelper.fastChatInspectSnapshot(sub)
                        if s.role == "AXRow" && (s.subrole == "AXTableRow" || s.subrole.isEmpty) {
                            appendRow(sub)
                            continue
                        }
                        if d < 3 {
                            for c in s.children.suffix(8) {
                                subStack.append((c, d + 1))
                            }
                        }
                    }
                }
            }
        }

        // directRows 来自 Composer 优先正序遍历，倒序后即为自底向上（最新消息在前）
        // 若已知 composerFrame，过滤掉明确落在侧边栏或右侧文件抽屉列的 directRows
        for r in directRows.reversed() {
            if rows.count >= 16 { break }
            if let cf = composerFrame, cf.width >= 80, let rf = AXHelper.frame(r), rf.width >= 40 {
                if rf.minX >= cf.maxX - 16 || rf.maxX <= cf.minX + 16 { continue }
            }
            appendRow(r)
        }
        return rows
    }

    /// 从当前打开的 Gemini 窗口中提取：是否在生成、输入框句柄、最后一条用户消息、最后一条 AI 回复和报错横幅
    static func inspectActiveChat(
        in windows: [AXUIElement],
        preferredWindow: AXUIElement? = nil
    ) -> GeminiChatTurnSnapshot {
        let targetWindows = resolveCandidateWindows(in: windows, preferredWindow: preferredWindow)
        let deadline = Date().addingTimeInterval(3.8)

        var isStreaming = false
        var composerTextArea: AXUIElement? = nil
        var composerDraftEmpty = true
        var sendButton: AXUIElement? = nil
        var errorBanner: String? = nil
        var messageRows: [AXUIElement] = []

        for win in targetWindows {
            if Date() >= deadline { break }
            let pass1Deadline = min(deadline, Date().addingTimeInterval(1.8))
            let chrome = scanWindowChromeAndComposer(
                win,
                deadline: pass1Deadline,
                maxNodes: 450,
                collectTablesAndBanners: true
            )
            let composerFrame = chrome.composer.flatMap { AXHelper.frame($0.element) }
            let rows = collectBottomMessageRows(
                from: chrome.tables,
                directRows: chrome.directRows,
                composerFrame: composerFrame,
                deadline: deadline
            )

            // 跳过不含聊天区与输入框的非聊天窗口（如设置窗、空白辅助窗）
            if chrome.composer == nil && rows.isEmpty && !chrome.isStreaming && chrome.sendButton == nil {
                continue
            }

            isStreaming = chrome.isStreaming
            composerTextArea = chrome.composer?.element
            composerDraftEmpty = chrome.composer?.draftEmpty ?? true
            sendButton = chrome.sendButton
            errorBanner = chrome.errorBanner
            messageRows = rows
            break
        }

        // messageRows 按自底向上顺序收集（最新消息在前）
        // 收集最近一轮 AI 回复（直到遇到最近一条用户消息即停止，避免串入上一轮旧回复）
        var assistantSegments: [String] = []
        var lastUserMessage = ""

        for row in messageRows.prefix(12) {
            if Date() >= deadline { break }
            let extracted = extractRowContent(row, deadline: deadline)
            if extracted.isDisclaimer || extracted.text.isEmpty { continue }
            if !extracted.isUserMessage && !extracted.isAssistantMessage && isSideDrawerFileListRow(extracted.text) {
                continue
            }
            if extracted.isUserMessage {
                lastUserMessage = extracted.text
                break
            } else {
                if assistantSegments.count < 3 {
                    assistantSegments.append(extracted.text)
                }
            }
        }
        let lastAssistantReply = assistantSegments.reversed().joined(separator: "\n")

        return GeminiChatTurnSnapshot(
            isStreaming: isStreaming,
            composerTextArea: composerTextArea,
            composerDraftEmpty: composerDraftEmpty,
            sendButton: sendButton,
            lastUserMessage: String(lastUserMessage.suffix(600)),
            lastAssistantReply: String(lastAssistantReply.suffix(3600)),
            errorBanner: errorBanner
        )
    }

    private static func extractRowContent(
        _ row: AXUIElement,
        deadline: Date = Date().addingTimeInterval(2.0)
    ) -> (text: String, isUserMessage: Bool, isAssistantMessage: Bool, isDisclaimer: Bool) {
        var chunks: [String] = []
        var isUser = false
        var isAssistant = false
        var isDisclaimer = false

        func walk(_ node: AXUIElement, depth: Int, nodeBudget: inout Int) {
            if nodeBudget <= 0 || isDisclaimer || Date() >= deadline { return }
            nodeBudget -= 1

            let snap = AXHelper.fastChatInspectSnapshot(node)
            let role = snap.role
            let id = snap.identifier

            if id == "copy-button" || id.hasPrefix("thumb-up") || id.hasPrefix("thumb-down") {
                isAssistant = true
                return
            }

            let isUserMarker = id.contains("userMessage") || id.contains("tab_stop_取消-tab_stop_更新") || id.contains("tab_stop_Cancel")
            if isUserMarker || role == "AXTextArea" || role == "AXStaticText" {
                let val = AXHelper.valueText(node).trimmingCharacters(in: .whitespacesAndNewlines)
                let desc = val.isEmpty ? snap.desc.trimmingCharacters(in: .whitespacesAndNewlines) : ""
                if desc.contains("Gemini 是一款 AI 工具") || desc.lowercased().contains("gemini is an ai tool") || val.contains("Gemini 是一款 AI 工具") {
                    isDisclaimer = true
                    return
                }
                let txt = !val.isEmpty ? val : desc
                if isUserMarker {
                    isUser = true
                    if !txt.isEmpty { chunks.append(txt) }
                    return
                }
                if txt.count >= 2 && txt != "已收起" && txt != "已完成" && txt != "Collapsed" {
                    chunks.append(txt)
                }
            }

            if depth < 12 {
                let kids = snap.children
                if kids.count > 28 {
                    // 长回复同时保留头部前 8（识别消息类型/免责声明）+ 尾部后 24（确保末尾结论/POLICY_DECISION_DENY/「请回复继续」永不截断）
                    // 并限制头部最多占用 1/3（上限 60 节点）预算，彻底防止头部折叠工具卡片饿死尾部正文
                    let head = kids.prefix(8)
                    let tail = kids.suffix(24)
                    var headBudget = min(nodeBudget / 3, 60)
                    let headInitial = headBudget
                    for c in head {
                        walk(c, depth: depth + 1, nodeBudget: &headBudget)
                        if isDisclaimer || Date() >= deadline { return }
                    }
                    let headUsed = headInitial - headBudget
                    nodeBudget = max(0, nodeBudget - headUsed)
                    for c in tail {
                        walk(c, depth: depth + 1, nodeBudget: &nodeBudget)
                        if isDisclaimer || Date() >= deadline { return }
                    }
                } else {
                    for c in kids {
                        walk(c, depth: depth + 1, nodeBudget: &nodeBudget)
                        if isDisclaimer || Date() >= deadline { return }
                    }
                }
            }
        }

        var budget = 240
        walk(row, depth: 0, nodeBudget: &budget)
        if isDisclaimer {
            return ("", false, false, true)
        }

        // 去重拼接文本片段
        var dedup: [String] = []
        var seen = Set<String>()
        for c in chunks {
            let clean = c.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, !seen.contains(clean) else { continue }
            seen.insert(clean)
            dedup.append(clean)
        }
        return (dedup.joined(separator: "\n"), isUser, isAssistant, isDisclaimer)
    }

    /// 定位 Composer 所在的最小祖先容器（用于轮询 send_button / stop_button，避免整窗重扫）
    private static func findComposerContainer(for textArea: AXUIElement) -> AXUIElement? {
        var container: AXUIElement? = nil
        var cur: AXUIElement? = AXHelper.elementAttr(textArea, kAXParentAttribute)
        var hops = 0
        while let p = cur, hops < 4 {
            let r = AXHelper.role(p)
            if r == "AXWindow" || r == "AXApplication" || r == "AXSplitGroup" { break }
            container = p
            cur = AXHelper.elementAttr(p, kAXParentAttribute)
            hops += 1
        }
        return container
    }

    /// 发送轮询专用极速探测（~0.35s 预算，仅查 composer 容器与浅层控件，绝不重扫 1100 节点与历史消息行）
    private static func probeComposerControls(
        composerTextArea: AXUIElement,
        composerContainer: AXUIElement?,
        targetWindows: [AXUIElement],
        knownSendButton: AXUIElement?,
        placeholder: String,
        desc: String,
        wantSendButton: Bool,
        budget: TimeInterval = 0.35
    ) -> (sendButton: AXUIElement?, sendEnabled: Bool, isStreaming: Bool, draftEmpty: Bool) {
        let deadline = Date().addingTimeInterval(budget)

        // 1) 直接读取 ta 的 AXValue（校验元素未失效，避免 SwiftUI 重建后 stale element 误报为空）
        var rawValObj: CFTypeRef?
        let valErr = AXUIElementCopyAttributeValue(composerTextArea, kAXValueAttribute as CFString, &rawValObj)
        var draftEmpty: Bool? = nil
        if valErr == .success {
            let valStr: String
            if let s = rawValObj as? String {
                valStr = s
            } else if let a = rawValObj as? NSAttributedString {
                valStr = a.string
            } else {
                valStr = ""
            }
            draftEmpty = AXHelper.isComposerValueEmpty(valStr, placeholder: placeholder, desc: desc)
        }

        // 发送后验证快速路径：仅需确认已发出，若原 ta 仍存活且草稿已清空则直接确认（零额外 IPC）
        if !wantSendButton && draftEmpty == true {
            return (nil, false, false, true)
        }

        // 2) 检查已知 send_button 是否有效且已启用
        var foundSendBtn: AXUIElement? = nil
        var sendEnabled = false
        var isStreaming = false
        if wantSendButton, let known = knownSendButton, AXHelper.identifier(known) == "send_button" {
            foundSendBtn = known
            sendEnabled = (AXHelper.boolAttr(known, kAXEnabledAttribute) == true)
        }

        // 3) 在 Composer 容器内极速定位 send_button / stop_button（通常仅 10~40 个节点）
        func scanButtons(in root: AXUIElement, maxNodes: Int) {
            var stack: [(AXUIElement, Int)] = [(root, 0)]
            var visited = 0
            while let (node, depth) = stack.popLast() {
                visited += 1
                if visited > maxNodes || (visited % 8 == 0 && Date() >= deadline) { break }
                let snap = AXHelper.fastChatInspectSnapshot(node)
                let role = snap.role
                if composerPrunedRoles.contains(role) || role == "AXTable" || role == "AXRow" { continue }
                if role == "AXButton" {
                    if snap.identifier == "stop_button" {
                        isStreaming = true
                    } else if snap.identifier == "send_button" {
                        foundSendBtn = node
                        sendEnabled = snap.enabled
                    }
                    continue
                }
                if depth < 12 {
                    let kids = snap.children
                    let slice: [AXUIElement] = kids.count <= 48 ? kids : (Array(kids.prefix(32)) + Array(kids.suffix(16)))
                    for c in slice.reversed() {
                        stack.append((c, depth + 1))
                    }
                }
            }
        }

        if let container = composerContainer {
            scanButtons(in: container, maxNodes: 90)
        }

        // 4) 若容器内未见目标按钮或原 ta 句柄失效，在目标窗口做浅层 Composer 优先兜底扫描（不扫消息行）
        let needFallback: Bool
        if wantSendButton {
            needFallback = (!isStreaming && (foundSendBtn == nil || !sendEnabled)) || draftEmpty == nil
        } else {
            needFallback = !isStreaming && (draftEmpty != true)
        }
        if needFallback {
            for win in targetWindows {
                if Date() >= deadline { break }
                let shallow = scanWindowChromeAndComposer(
                    win,
                    deadline: deadline,
                    maxNodes: 220,
                    collectTablesAndBanners: false
                )
                if shallow.isStreaming {
                    isStreaming = true
                }
                if wantSendButton, let sb = shallow.sendButton {
                    foundSendBtn = sb
                    sendEnabled = (AXHelper.boolAttr(sb, kAXEnabledAttribute) == true)
                }
                if draftEmpty == nil, let freshComp = shallow.composer {
                    draftEmpty = freshComp.draftEmpty
                }
                if isStreaming || (wantSendButton && foundSendBtn != nil && sendEnabled) || (!wantSendButton && draftEmpty == true) {
                    break
                }
            }
        }

        return (foundSendBtn, sendEnabled, isStreaming, draftEmpty ?? false)
    }

    /// 零焦点后台发送续跑文本：写入 AXValue -> 轻量轮询等待 send_button 启用 -> AXPress 点击发送
    static func sendBackgroundReply(
        text: String,
        in windows: [AXUIElement],
        dryRun: Bool,
        preferredWindow: AXUIElement? = nil,
        existingSnapshot: GeminiChatTurnSnapshot? = nil,
        isCancelled: (() -> Bool)? = nil
    ) -> (sent: Bool, note: String) {
        let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return (false, "回复文本为空") }
        if isCancelled?() == true {
            return (false, "请求已取消或超时，跳过发送")
        }

        let snap = existingSnapshot ?? inspectActiveChat(in: windows, preferredWindow: preferredWindow)
        if snap.isStreaming {
            return (false, "会话已恢复运行（检测到 stop_button），跳过发送")
        }
        guard let ta = snap.composerTextArea else {
            return (false, "未找到底部输入区 AXTextArea")
        }
        guard snap.composerDraftEmpty else {
            return (false, "输入框存在未发送草稿，已跳过避免覆盖用户输入")
        }
        if dryRun {
            return (true, "[DRY-RUN] 模拟发送「\(clean)」")
        }
        if isCancelled?() == true {
            return (false, "写入输入区前请求已取消或超时，跳过发送")
        }

        let taPlaceholder = AXHelper.placeholderValue(ta).trimmingCharacters(in: .whitespacesAndNewlines)
        let taDesc = AXHelper.desc(ta).trimmingCharacters(in: .whitespacesAndNewlines)
        let composerContainer = findComposerContainer(for: ta)
        let resolvedWin = preferredWindow ?? AXHelper.elementAttr(ta, kAXWindowAttribute)
        let targetWindows = resolveCandidateWindows(in: windows, preferredWindow: resolvedWin)

        let setErr = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, clean as CFTypeRef)
        guard setErr == .success else {
            return (false, "写入输入区 AXValue 失败 (AXError=\(setErr.rawValue))")
        }

        // 等待原生 send_button 出现并启用（最多 1.4s，单次轻量探测 <= 0.30s）
        let deadline = Date().addingTimeInterval(1.4)
        var readySendBtn: AXUIElement? = nil
        var knownSendBtn: AXUIElement? = snap.sendButton
        while Date() < deadline {
            if isCancelled?() == true {
                _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
                return (false, "等待 send_button 期间请求已取消，已清空草稿")
            }
            usleep(60_000)
            if isCancelled?() == true {
                _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
                return (false, "等待 send_button 期间请求已取消，已清空草稿")
            }
            let probe = probeComposerControls(
                composerTextArea: ta,
                composerContainer: composerContainer,
                targetWindows: targetWindows,
                knownSendButton: knownSendBtn,
                placeholder: taPlaceholder,
                desc: taDesc,
                wantSendButton: true,
                budget: 0.30
            )
            if probe.isStreaming {
                _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
                return (false, "等待发送期间检测到会话已恢复运行 (stop_button)，已清空草稿")
            }
            if let sb = probe.sendButton {
                knownSendBtn = sb
                if probe.sendEnabled {
                    readySendBtn = sb
                    break
                }
            }
        }

        if isCancelled?() == true {
            _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
            return (false, "点击发送前请求已取消或超时，已清空草稿避免重复发送")
        }

        guard let sendBtn = readySendBtn else {
            // 回滚清空测试写入的文本，不留脏草稿
            _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
            return (false, "写入后未发现可用的原生 send_button，已清空草稿")
        }

        let pressErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
        guard pressErr == .success else {
            _ = AXUIElementSetAttributeValue(ta, kAXValueAttribute as CFString, "" as CFTypeRef)
            return (false, "点击 send_button 失败 (AXError=\(pressErr.rawValue))")
        }

        // 验证发送生效（输入区清空或 stop_button 出现，最多等 1.6s，仅用轻量探测）
        let verifyDeadline = Date().addingTimeInterval(1.6)
        while Date() < verifyDeadline {
            usleep(80_000)
            let probe = probeComposerControls(
                composerTextArea: ta,
                composerContainer: composerContainer,
                targetWindows: targetWindows,
                knownSendButton: nil,
                placeholder: taPlaceholder,
                desc: taDesc,
                wantSendButton: false,
                budget: 0.30
            )
            if probe.isStreaming || probe.draftEmpty {
                return (true, "已后台发送「\(clean)」")
            }
        }
        return (false, "点击发送后 1.6s 内未确认发出")
    }
}
