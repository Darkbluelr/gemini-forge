import Foundation
import AppKit
import ApplicationServices

extension AXHelper {
    // MARK: - Gemini 澄清提问多选卡片（ElicitationCardView）识别与首项提取

    enum ElicitationControlKind: Equatable {
        case option
        case nextStep
        case submit
        case nonOptionControl
    }

    struct ElicitationOptionCandidate {
        let element: AXUIElement
        let label: String
        let rawValue: String
        let isSelectedAttr: Bool
        let minY: CGFloat
        let orderIndex: Int
    }

    struct ElicitationCardInfo {
        let cardElement: AXUIElement
        let questionText: String
        let pageIndicator: String
        let options: [ElicitationOptionCandidate]
        let hasAnySelectedOption: Bool
        let nextButton: (element: AXUIElement, label: String)?
        let submitButton: (element: AXUIElement, label: String)?
        let hasSecureField: Bool
    }

    /// 匹配 Gemini ElicitationCardView 容器标签（ELICITATION_CARD_ACCESSIBILITY_LABEL）
    static func isElicitationCardContainerLabel(desc: String, title: String) -> Bool {
        let combined = normalizeText(!desc.isEmpty ? desc : title).lowercased()
        guard !combined.isEmpty else { return false }
        return combined.contains("clarifying questions") ||
            combined.contains("澄清问题") ||
            combined.contains("信息收集卡片")
    }

    /// 判断按钮是否为澄清提问卡片内的特征控件（用于不依赖外层英文无障碍标签时的结构反查）
    static func isElicitationCardTriggerControl(label: String, help: String) -> Bool {
        let lowLabel = stripShortcutSuffix(normalizeText(SecurityPolicy.normalizeQuotes(label))).lowercased()
        let lowHelp = normalizeText(help).lowercased()
        if lowHelp.contains("关闭信息收集卡片") || lowHelp.contains("dismiss elicitation") {
            return true
        }
        let triggers: Set<String> = [
            "添加其他回答", "add something else", "add another response", "add another answer",
            "上一个问题", "previous question", "下一个问题", "next question",
            "跳过", "skip"
        ]
        return triggers.contains(lowLabel)
    }

    /// 将澄清提问卡片内的可点击控件分类为：答案选项 / 下一题 / 提交 / 非选项辅助按钮
    static func classifyElicitationControl(label: String, help: String) -> ElicitationControlKind {
        let clean = stripShortcutSuffix(normalizeText(SecurityPolicy.normalizeQuotes(label)))
        let low = clean.lowercased()
        let lowHelp = normalizeText(help).lowercased()
        if low.isEmpty { return .nonOptionControl }

        if lowHelp.contains("关闭信息收集卡片") || lowHelp.contains("dismiss elicitation") ||
           lowHelp.contains("屏幕截图") || lowHelp.contains("screenshot") {
            return .nonOptionControl
        }

        if low == "提交" || low == "submit" {
            return .submit
        }
        if low == "下一题" || low == "next" {
            return .nextStep
        }

        let nonOptionExact: Set<String> = [
            "上一个问题", "previous question",
            "下一个问题", "next question",
            "关闭", "close",
            "跳过", "skip",
            "取消", "cancel",
            "添加其他回答", "add something else", "add another response", "add another answer", "something else",
            "添加选项", "add option",
            "你的回答", "your answer",
            "屏幕截图预览", "screenshot preview"
        ]
        if nonOptionExact.contains(low) {
            return .nonOptionControl
        }
        if low.hasPrefix("添加其他回答") || low.hasPrefix("add something else") ||
           low.hasPrefix("你的回答") || low.hasPrefix("your answer") {
            return .nonOptionControl
        }
        if isElicitationPageIndicator(clean) {
            return .nonOptionControl
        }
        return .option
    }

    static func isElicitationPageIndicator(_ text: String) -> Bool {
        let clean = normalizeText(text)
        guard !clean.isEmpty, clean.count <= 32 else { return false }
        let patterns = [
            #"^\d+\s*/\s*\d+$"#,
            #"^第\s*\d+\s*题（共\s*\d+\s*题）$"#,
            #"(?i)^question\s+\d+\s+of\s+\d+$"#
        ]
        return patterns.contains { clean.range(of: $0, options: .regularExpression) != nil }
    }

    static func isExplicitUnselectedValue(_ rawValue: String) -> Bool {
        let low = normalizeText(rawValue).lowercased()
        return low == "未选中" || low == "not selected" || low == "0" || low == "false"
    }

    static func isExplicitSelectedValue(_ rawValue: String) -> Bool {
        let low = normalizeText(rawValue).lowercased()
        return low == "已选中" || low == "已选定" || low == "selected" || low == "1" || low == "true"
    }

    /// 专门用于澄清提问选项的标签解析（跳过 AXValue 里的 "未选中"/"Not selected"，确保读出选项正文）
    private static func resolvedElicitationControlLabel(_ element: AXUIElement, snap: NodeSnapshot) -> String {
        let t = normalizeText(snap.title)
        if !t.isEmpty { return t }

        let d = normalizeText(snap.desc)
        if !d.isEmpty { return d }

        if let titleUI = elementAttr(element, kAXTitleUIElementAttribute) {
            let tv = normalizeText(valueText(titleUI).isEmpty ? title(titleUI) : valueText(titleUI))
            if !tv.isEmpty { return tv }
        }

        var childParts: [String] = []
        var visited = Set<AXElementBox>()
        var count = 0
        func walk(_ el: AXUIElement, depth: Int) {
            guard depth <= 5, count < 24 else { return }
            let box = AXElementBox(element: el)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            count += 1
            if depth > 0 {
                let s = fastWatchSnapshot(el)
                if s.role == "AXStaticText" || s.role == "AXHeading" {
                    let txt = normalizeText(!s.value.isEmpty ? s.value : (!s.title.isEmpty ? s.title : s.desc))
                    if !txt.isEmpty { childParts.append(txt) }
                    return
                }
                if depth < 5 {
                    for c in s.children {
                        walk(c, depth: depth + 1)
                        if count >= 24 { break }
                    }
                }
            } else {
                for c in snap.children {
                    walk(c, depth: 1)
                    if count >= 24 { break }
                }
            }
        }
        walk(element, depth: 0)
        let combined = normalizeText(childParts.joined(separator: " "))
        if !combined.isEmpty { return combined }

        let v = normalizeText(snap.value)
        if !v.isEmpty && !isExplicitUnselectedValue(v) && !isExplicitSelectedValue(v) {
            return v
        }
        return ""
    }

    /// 从卡片内特征按钮反查外层 ElicitationCard AXGroup 容器
    static func findElicitationCardAncestor(from element: AXUIElement) -> AXUIElement? {
        var cur: AXUIElement? = elementAttr(element, kAXParentAttribute)
        var hops = 0
        var fallbackCandidate: AXUIElement? = nil
        while let parent = cur, hops < 5 {
            let r = role(parent)
            if r == "AXWindow" || r == "AXApplication" || r == "AXSplitGroup" || r == "AXScrollArea" || r == "AXToolbar" || r == "AXRow" {
                break
            }
            if r == "AXGroup" {
                let d = desc(parent)
                let t = title(parent)
                if isElicitationCardContainerLabel(desc: d, title: t) {
                    return parent
                }
                if fallbackCandidate == nil {
                    let kids = elementsAttr(parent, kAXChildrenAttribute)
                    if kids.count >= 2 && kids.count <= 40 {
                        fallbackCandidate = parent
                    }
                } else {
                    let kids = elementsAttr(parent, kAXChildrenAttribute)
                    if kids.count >= 3 && kids.count <= 40 {
                        fallbackCandidate = parent
                    }
                }
            }
            cur = elementAttr(parent, kAXParentAttribute)
            hops += 1
        }
        return fallbackCandidate
    }

    /// 解析澄清提问卡片：按屏幕从上到下顺序提取问题、页码、可选项（保证第 1 项为视觉顶部首项）、选中态及下一题/提交按钮
    static func inspectElicitationCard(_ cardElement: AXUIElement, requireSignature: Bool = false) -> ElicitationCardInfo? {
        var visited = Set<AXElementBox>()
        var nodeCount = 0
        let maxNodes = 180
        var hasSecureField = false
        var signatureHits = 0
        var pageIndicator = ""
        var textParts: [String] = []
        var seenText = Set<String>()
        var rawOptions: [ElicitationOptionCandidate] = []
        var nextBtn: (element: AXUIElement, label: String)? = nil
        var submitBtn: (element: AXUIElement, label: String)? = nil

        let rootDesc = desc(cardElement)
        let rootTitle = title(cardElement)
        if isElicitationCardContainerLabel(desc: rootDesc, title: rootTitle) {
            signatureHits += 2
        }

        func hasClickableDescendant(_ elem: AXUIElement, depth: Int) -> Bool {
            guard depth <= 3 else { return false }
            let kids = elementsAttr(elem, kAXChildrenAttribute)
            for k in kids {
                let kr = role(k)
                if DIRECT_BUTTON_ROLES.contains(kr) || kr == "AXCheckBox" || kr == "AXRadioButton" {
                    return true
                }
                if kr == "AXGroup" && hasClickableDescendant(k, depth: depth + 1) {
                    return true
                }
            }
            return false
        }

        func walk(_ elem: AXUIElement, depth: Int) {
            guard depth <= 8, nodeCount < maxNodes else { return }
            let box = AXElementBox(element: elem)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            nodeCount += 1

            let snap = fastWatchSnapshot(elem)
            let r = snap.role
            let sr = subrole(elem)

            if r == "AXSecureTextField" || sr == "AXSecureTextField" {
                hasSecureField = true
                return
            }
            if r == "AXTextField" || r == "AXTextArea" {
                let p = normalizeText(stringAttr(elem, kAXPlaceholderValueAttribute) ?? snap.desc).lowercased()
                if p.contains("添加其他回答") || p.contains("add something else") || p.contains("你的回答") || p.contains("your answer") {
                    signatureHits += 1
                }
                return
            }

            let isDirectOptionControl = DIRECT_BUTTON_ROLES.contains(r) || r == "AXCheckBox" || r == "AXRadioButton"
            let isLeafPressableGroup = (depth > 0 && r == "AXGroup" && snap.enabled &&
                snap.children.count <= 8 &&
                actionNames(elem).contains(kAXPressAction as String) &&
                !hasClickableDescendant(elem, depth: 0))

            if isDirectOptionControl || isLeafPressableGroup {
                let h = help(elem)
                let lbl = resolvedElicitationControlLabel(elem, snap: snap)
                let lowLbl = stripShortcutSuffix(lbl).lowercased()
                if isElicitationCardTriggerControl(label: lbl, help: h) {
                    signatureHits += 1
                }
                if isExplicitUnselectedValue(snap.value) {
                    signatureHits += 1
                }

                guard snap.enabled else { return }
                switch classifyElicitationControl(label: lbl, help: h) {
                case .submit:
                    signatureHits += 1
                    submitBtn = (elem, lbl)
                case .nextStep:
                    signatureHits += 1
                    nextBtn = (elem, lbl)
                case .nonOptionControl:
                    if isElicitationPageIndicator(lbl) && pageIndicator.isEmpty {
                        pageIndicator = lbl
                        signatureHits += 1
                    } else if lowLbl == "跳过" || lowLbl == "skip" {
                        signatureHits += 1
                    }
                case .option:
                    let actions = actionNames(elem)
                    if actions.contains(kAXPressAction as String) {
                        let minY = frame(elem)?.minY ?? CGFloat(rawOptions.count * 40)
                        let selAttr = boolAttr(elem, kAXSelectedAttribute) ?? false
                        rawOptions.append(ElicitationOptionCandidate(
                            element: elem,
                            label: lbl,
                            rawValue: snap.value,
                            isSelectedAttr: selAttr,
                            minY: minY,
                            orderIndex: rawOptions.count
                        ))
                    }
                }
                return
            }

            if r == "AXStaticText" || r == "AXHeading" {
                let txt = normalizeText(!snap.value.isEmpty ? snap.value : (!snap.title.isEmpty ? snap.title : snap.desc))
                if !txt.isEmpty {
                    if isElicitationPageIndicator(txt) {
                        if pageIndicator.isEmpty { pageIndicator = txt }
                        signatureHits += 1
                    } else if !seenText.contains(txt) {
                        let lowTxt = txt.lowercased()
                        if lowTxt == "添加其他回答" || lowTxt == "add something else" {
                            signatureHits += 1
                        } else if !isElicitationCardContainerLabel(desc: txt, title: "") {
                            seenText.insert(txt)
                            textParts.append(txt)
                        }
                    }
                }
                return
            }

            // 保持自然正序遍历（确保选项顺序不颠倒）
            for child in snap.children {
                walk(child, depth: depth + 1)
                if nodeCount >= maxNodes { break }
            }
        }

        walk(cardElement, depth: 0)

        if requireSignature && signatureHits < 2 {
            return nil
        }

        // 按屏幕视觉 Y 坐标从上到下排序，确保 options[0] 绝对是第 1 个选项
        let sortedOptions = rawOptions.sorted { a, b in
            if abs(a.minY - b.minY) > 4.0 {
                return a.minY < b.minY
            }
            return a.orderIndex < b.orderIndex
        }

        let anyExplicitUnselected = sortedOptions.contains { isExplicitUnselectedValue($0.rawValue) }
        let hasAnySelected = sortedOptions.contains { opt in
            if opt.isSelectedAttr { return true }
            if isExplicitSelectedValue(opt.rawValue) { return true }
            if anyExplicitUnselected && opt.rawValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
            return false
        }

        let questionText = normalizeText(textParts.joined(separator: " | "), maxLength: 600)
        return ElicitationCardInfo(
            cardElement: cardElement,
            questionText: questionText,
            pageIndicator: pageIndicator,
            options: sortedOptions,
            hasAnySelectedOption: hasAnySelected,
            nextButton: nextBtn,
            submitButton: submitBtn,
            hasSecureField: hasSecureField
        )
    }
}
