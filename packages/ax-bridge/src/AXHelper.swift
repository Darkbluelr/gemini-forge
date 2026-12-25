import Foundation
import AppKit
import ApplicationServices

// ============================================================================
// MARK: - AXUIElement 批量读取与辅助封装（单次批量 IPC + SwiftUI/Electron 兼容）
// ============================================================================

struct AXElementBox: Hashable {
    let element: AXUIElement

    func hash(into hasher: inout Hasher) {
        hasher.combine(CFHash(element))
    }

    static func == (lhs: AXElementBox, rhs: AXElementBox) -> Bool {
        return CFEqual(lhs.element, rhs.element)
    }
}

struct NodeSnapshot {
    let role: String
    let subrole: String
    let title: String
    let desc: String
    let identifier: String
    let value: String
    let enabled: Bool
    let visibleChildren: [AXUIElement]
    let children: [AXUIElement]
    let sheets: [AXUIElement]
}

struct ParentContext {
    let windowTitle: String
    let toolName: String?
    let nonButtonText: String
    let rawCardText: String
    let decodedCardText: String
    let displayTextForLog: String
    let hasSecureField: Bool
    let hasEditableTextField: Bool
    let appearsTruncated: Bool
    let hasCollapsedDisclosure: Bool
    let insideToolbar: Bool
    let insideDialogOrSheet: Bool
    let insideTurnNavigation: Bool
    let hasSiblingCancelOrSecondaryButton: Bool

    init(
        windowTitle: String,
        toolName: String?,
        nonButtonText: String,
        rawCardText: String,
        decodedCardText: String,
        displayTextForLog: String,
        hasSecureField: Bool,
        hasEditableTextField: Bool = false,
        appearsTruncated: Bool,
        hasCollapsedDisclosure: Bool,
        insideToolbar: Bool = false,
        insideDialogOrSheet: Bool = false,
        insideTurnNavigation: Bool = false,
        hasSiblingCancelOrSecondaryButton: Bool = false
    ) {
        self.windowTitle = windowTitle
        self.toolName = toolName
        self.nonButtonText = nonButtonText
        self.rawCardText = rawCardText
        self.decodedCardText = decodedCardText
        self.displayTextForLog = displayTextForLog
        self.hasSecureField = hasSecureField
        self.hasEditableTextField = hasEditableTextField
        self.appearsTruncated = appearsTruncated
        self.hasCollapsedDisclosure = hasCollapsedDisclosure
        self.insideToolbar = insideToolbar
        self.insideDialogOrSheet = insideDialogOrSheet
        self.insideTurnNavigation = insideTurnNavigation
        self.hasSiblingCancelOrSecondaryButton = hasSiblingCancelOrSecondaryButton
    }
}

enum AXHelper {
    private static let fastWatchAttrs: CFArray = [
        kAXRoleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXIdentifierAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute,
        "AXSheets"
    ] as CFArray

    /// 侧边栏专用轻量属性组（跳过 AXValue/AXVisibleChildren/AXSheets，降低高负载下 135+ 侧边栏节点的 IPC 开销）
    private static let fastSidebarAttrs: CFArray = [
        kAXRoleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXIdentifierAttribute,
        kAXEnabledAttribute,
        kAXChildrenAttribute
    ] as CFArray

    /// 聊天检查器专用轻量属性组（单次批量 IPC，不读取昂贵的 AXValue）
    private static let fastChatInspectAttrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXIdentifierAttribute,
        kAXDescriptionAttribute,
        kAXEnabledAttribute,
        kAXChildrenAttribute
    ] as CFArray

    private static let fullInspectAttrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXIdentifierAttribute,
        kAXValueAttribute,
        kAXEnabledAttribute,
        kAXVisibleChildrenAttribute,
        kAXChildrenAttribute,
        "AXSheets"
    ] as CFArray

    private static let contextScanAttrs: CFArray = [
        kAXRoleAttribute,
        kAXSubroleAttribute,
        kAXTitleAttribute,
        kAXDescriptionAttribute,
        kAXValueAttribute,
        kAXExpandedAttribute,
        kAXChildrenAttribute
    ] as CFArray

    static func checkAccessibilityPermission(prompt: Bool) -> Bool {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: prompt] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @discardableResult
    static func enableManualAccessibility(pid: pid_t, enableEnhancedUI: Bool) -> (manual: AXError, enhanced: AXError?) {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.6)
        let manualErr = AXUIElementSetAttributeValue(
            appElement,
            "AXManualAccessibility" as CFString,
            kCFBooleanTrue
        )
        var enhancedErr: AXError? = nil
        if enableEnhancedUI {
            enhancedErr = AXUIElementSetAttributeValue(
                appElement,
                "AXEnhancedUserInterface" as CFString,
                kCFBooleanTrue
            )
        }
        return (manualErr, enhancedErr)
    }

    private static func extractString(_ raw: AnyObject?) -> String {
        guard let raw = raw else { return "" }
        if let s = raw as? String { return s }
        if let a = raw as? NSAttributedString { return a.string }
        return ""
    }

    private static func extractBool(_ raw: AnyObject?, defaultVal: Bool) -> Bool {
        guard let raw = raw else { return defaultVal }
        if let n = raw as? NSNumber { return n.boolValue }
        return defaultVal
    }

    private static func extractElements(_ raw: AnyObject?) -> [AXUIElement] {
        guard let arr = raw as? [AnyObject], !arr.isEmpty else { return [] }
        var out: [AXUIElement] = []
        out.reserveCapacity(arr.count)
        for item in arr where CFGetTypeID(item) == AXUIElementGetTypeID() {
            out.append(item as! AXUIElement)
        }
        return out
    }

    private static func emptyNodeSnapshot() -> NodeSnapshot {
        return NodeSnapshot(
            role: "",
            subrole: "",
            title: "",
            desc: "",
            identifier: "",
            value: "",
            enabled: true,
            visibleChildren: [],
            children: [],
            sheets: []
        )
    }

    private static func shouldAbortBatchFallback(_ err: AXError) -> Bool {
        return err == .invalidUIElement ||
               err == .cannotComplete ||
               err == .apiDisabled ||
               err == .notImplemented ||
               err == .failure
    }

    static func fastWatchSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fastWatchAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 9 else {
            // 超时(-25204)/失效(-25202)元素禁止回退 7 次串行 IPC（单节点最高会放大成 3.5s 阻塞）
            if shouldAbortBatchFallback(err) {
                return emptyNodeSnapshot()
            }
            let r = role(element)
            guard !r.isEmpty else { return emptyNodeSnapshot() }
            return NodeSnapshot(
                role: r,
                subrole: "",
                title: title(element),
                desc: desc(element),
                identifier: identifier(element),
                value: "",
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: "",
            title: extractString(arr[1]),
            desc: extractString(arr[2]),
            identifier: extractString(arr[3]),
            value: extractString(arr[4]),
            enabled: extractBool(arr[5], defaultVal: true),
            visibleChildren: extractElements(arr[6]),
            children: extractElements(arr[7]),
            sheets: extractElements(arr[8])
        )
    }

    static func fastSidebarSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fastSidebarAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 6 else {
            if shouldAbortBatchFallback(err) {
                return emptyNodeSnapshot()
            }
            let r = role(element)
            guard !r.isEmpty else { return emptyNodeSnapshot() }
            return NodeSnapshot(
                role: r,
                subrole: "",
                title: title(element),
                desc: desc(element),
                identifier: identifier(element),
                value: "",
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: "",
            title: extractString(arr[1]),
            desc: extractString(arr[2]),
            identifier: extractString(arr[3]),
            value: "",
            enabled: extractBool(arr[4], defaultVal: true),
            visibleChildren: [],
            children: extractElements(arr[5]),
            sheets: []
        )
    }

    static func fastChatInspectSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fastChatInspectAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 6 else {
            if shouldAbortBatchFallback(err) {
                return emptyNodeSnapshot()
            }
            let r = role(element)
            guard !r.isEmpty else { return emptyNodeSnapshot() }
            return NodeSnapshot(
                role: r,
                subrole: subrole(element),
                title: "",
                desc: desc(element),
                identifier: identifier(element),
                value: "",
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: extractString(arr[1]),
            title: "",
            desc: extractString(arr[3]),
            identifier: extractString(arr[2]),
            value: "",
            enabled: extractBool(arr[4], defaultVal: true),
            visibleChildren: [],
            children: extractElements(arr[5]),
            sheets: []
        )
    }

    static func fullInspectSnapshot(_ element: AXUIElement) -> NodeSnapshot {
        var values: CFArray?
        let err = AXUIElementCopyMultipleAttributeValues(
            element,
            fullInspectAttrs,
            AXCopyMultipleAttributeOptions(rawValue: 0),
            &values
        )
        guard err == .success, let arr = values as? [AnyObject], arr.count == 10 else {
            if shouldAbortBatchFallback(err) {
                return emptyNodeSnapshot()
            }
            let r = role(element)
            guard !r.isEmpty else { return emptyNodeSnapshot() }
            return NodeSnapshot(
                role: r,
                subrole: subrole(element),
                title: title(element),
                desc: desc(element),
                identifier: identifier(element),
                value: valueText(element),
                enabled: isEnabled(element),
                visibleChildren: [],
                children: elementsAttr(element, kAXChildrenAttribute),
                sheets: []
            )
        }
        return NodeSnapshot(
            role: extractString(arr[0]),
            subrole: extractString(arr[1]),
            title: extractString(arr[2]),
            desc: extractString(arr[3]),
            identifier: extractString(arr[4]),
            value: extractString(arr[5]),
            enabled: extractBool(arr[6], defaultVal: true),
            visibleChildren: extractElements(arr[7]),
            children: extractElements(arr[8]),
            sheets: extractElements(arr[9])
        )
    }

    static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    static func stringAttr(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let val = copyAttribute(element, attribute) else { return nil }
        if let str = val as? String { return str }
        if let attrStr = val as? NSAttributedString { return attrStr.string }
        return nil
    }

    static func boolAttr(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let val = copyAttribute(element, attribute) else { return nil }
        if let num = val as? NSNumber { return num.boolValue }
        return nil
    }

    static func elementAttr(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let val = copyAttribute(element, attribute),
              CFGetTypeID(val) == AXUIElementGetTypeID() else {
            return nil
        }
        return (val as! AXUIElement)
    }

    static func elementsAttr(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let val = copyAttribute(element, attribute),
              let arr = val as? [AnyObject] else {
            return []
        }
        return extractElements(arr as AnyObject)
    }

    /// 读取侧边栏 AXOutline 的行列表：优先使用 kAXVisibleRowsAttribute，避免频繁查询 kAXChildrenAttribute
    /// 触发 macOS SwiftUI List / NSOutlineView 强制物化离屏行与重算行高导致左边栏抖动；
    /// 仅在 kAXVisibleRowsAttribute 为空时（非标准控件或 Electron）回退至 kAXChildrenAttribute。
    static func outlineRowsPreferVisible(_ outline: AXUIElement) -> (rows: [AXUIElement], usedVisibleOnly: Bool) {
        let visRows = elementsAttr(outline, kAXVisibleRowsAttribute)
        if !visRows.isEmpty {
            return (visRows, true)
        }
        return (elementsAttr(outline, kAXChildrenAttribute), false)
    }

    static func actionNames(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(element, &names)
        guard err == .success, let list = names as? [String] else { return [] }
        return list
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        var pos = CGPoint.zero
        var size = CGSize.zero
        guard let posVal = copyAttribute(element, kAXPositionAttribute),
              CFGetTypeID(posVal) == AXValueGetTypeID(),
              let sizeVal = copyAttribute(element, kAXSizeAttribute),
              CFGetTypeID(sizeVal) == AXValueGetTypeID() else {
            return nil
        }
        let ok1 = AXValueGetValue(posVal as! AXValue, .cgPoint, &pos)
        let ok2 = AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
        return (ok1 && ok2) ? CGRect(origin: pos, size: size) : nil
    }

    static func role(_ element: AXUIElement) -> String { stringAttr(element, kAXRoleAttribute) ?? "" }
    static func subrole(_ element: AXUIElement) -> String { stringAttr(element, kAXSubroleAttribute) ?? "" }
    static func roleDesc(_ element: AXUIElement) -> String { stringAttr(element, kAXRoleDescriptionAttribute) ?? "" }
    static func title(_ element: AXUIElement) -> String { stringAttr(element, kAXTitleAttribute) ?? "" }
    static func desc(_ element: AXUIElement) -> String { stringAttr(element, kAXDescriptionAttribute) ?? "" }
    static func identifier(_ element: AXUIElement) -> String { stringAttr(element, kAXIdentifierAttribute) ?? "" }
    static func help(_ element: AXUIElement) -> String { stringAttr(element, kAXHelpAttribute) ?? "" }
    static func placeholderValue(_ element: AXUIElement) -> String { stringAttr(element, kAXPlaceholderValueAttribute) ?? "" }
    static func valueText(_ element: AXUIElement) -> String { stringAttr(element, kAXValueAttribute) ?? "" }
    static func isEnabled(_ element: AXUIElement) -> Bool { boolAttr(element, kAXEnabledAttribute) ?? true }

    private static let invisibleComposerChars = CharacterSet(charactersIn: "\u{200B}\u{200C}\u{200D}\u{FEFF}\u{FFFC}\u{2060}")

    /// 剥离输入区文本中的不可见 Unicode（ZWSP/ZWNJ/ZWJ/BOM/NSTextAttachment 等）并去除首尾空白
    static func stripInvisibleComposerChars(_ raw: String) -> String {
        let filteredScalars = raw.unicodeScalars.filter { !invisibleComposerChars.contains($0) }
        return String(String.UnicodeScalarView(filteredScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 判断底部输入框当前草稿是否为空（忽略不可见字符，且当 AXValue 仅镜像 placeholder 或 AXDescription 时视为空）
    static func isComposerValueEmpty(_ rawValue: String, placeholder: String, desc: String) -> Bool {
        let cleaned = stripInvisibleComposerChars(rawValue)
        if cleaned.isEmpty { return true }
        let cleanPlaceholder = stripInvisibleComposerChars(placeholder)
        if !cleanPlaceholder.isEmpty && cleaned == cleanPlaceholder { return true }
        let cleanDesc = stripInvisibleComposerChars(desc)
        if !cleanDesc.isEmpty && cleaned == cleanDesc { return true }
        return false
    }

    /// 判断窗口标题是否属于设置/用量限额/偏好设置等非主会话窗口（避免劫持侧边栏与聊天检查器）
    static func isNonChatUtilityWindowTitle(_ rawTitle: String) -> Bool {
        let low = normalizeText(rawTitle).lowercased()
        guard !low.isEmpty else { return false }
        let exactUtilityTitles: Set<String> = [
            "用量限额", "使用限额", "usage limit", "usage limits", "quota",
            "设置", "偏好设置", "settings", "preferences",
            "gemini 设置", "gemini 偏好设置", "gemini settings", "gemini preferences",
            "gemini 用量限额", "gemini usage limits"
        ]
        if exactUtilityTitles.contains(low) { return true }
        for sep in [" - ", " — ", " – "] {
            if let range = low.range(of: sep) {
                let lhs = String(low[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rhs = String(low[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if exactUtilityTitles.contains(lhs) || exactUtilityTitles.contains(rhs) {
                    return true
                }
                // 形如 "Gemini - <普通对话标题>" 时不因对话标题内顺带提及"设置"而误跳过主聊天窗
                if lhs == "gemini" {
                    return false
                }
            }
        }
        return low.contains("用量限额") ||
            low.contains("usage limit") ||
            low.contains("settings") ||
            low.contains("preferences") ||
            low.contains("偏好设置") ||
            low.hasPrefix("设置") ||
            low.hasSuffix("设置")
    }

    static func isNonChatUtilityWindow(_ window: AXUIElement) -> Bool {
        return isNonChatUtilityWindowTitle(title(window))
    }

    static func normalizeText(_ text: String, maxLength: Int? = nil) -> String {
        let collapsed = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let maxLength = maxLength, collapsed.count > maxLength {
            let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
            return String(collapsed[..<idx]) + "...(truncated)"
        }
        return collapsed
    }

    /// 剥离 macOS / SwiftUI 附加在 AXDescription 末尾的快捷键说明（如 "允许，键盘快捷键为 Command Return" -> "允许"）
    static func stripShortcutSuffix(_ raw: String) -> String {
        let clean = normalizeText(raw)
        guard !clean.isEmpty else { return "" }
        let patterns = [
            #"(?i)\s*[，,]\s*(?:键盘快捷键为|快捷键为|键盘快捷键|快捷键|(?:keyboard\s+)?shortcut(?:\s+is)?\b).*$"#,
            #"\s*[\(（][⌘⌥⌃⇧↩⏎⎋\sA-Za-z0-9+]+[\)）]$"#
        ]
        var result = clean
        for p in patterns {
            result = result.replacingOccurrences(of: p, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    static func matchTargetTitle(_ rawLabel: String, in targetLowerSet: Set<String>) -> String? {
        let clean = normalizeText(SecurityPolicy.normalizeQuotes(rawLabel))
        guard !clean.isEmpty else { return nil }
        if targetLowerSet.contains(clean.lowercased()) { return clean }
        let stripped = stripShortcutSuffix(clean)
        if !stripped.isEmpty && targetLowerSet.contains(stripped.lowercased()) {
            return stripped
        }
        return nil
    }

    static func hasShortcutSuffix(_ rawLabel: String) -> Bool {
        let clean = normalizeText(rawLabel)
        guard !clean.isEmpty else { return false }
        let stripped = stripShortcutSuffix(clean)
        return !stripped.isEmpty && stripped != clean
    }

    /// 判断同容器内的相邻按钮是否为「取消 / 拒绝 / 停止 / 稍后」等确认卡副按钮
    static func isSecondaryOrCancelButtonLabel(_ rawLabel: String) -> Bool {
        let clean = normalizeText(SecurityPolicy.normalizeQuotes(rawLabel))
        guard !clean.isEmpty else { return false }
        let lowFull = clean.lowercased()
        if lowFull.contains("escape") || lowFull.contains("⎋") {
            return true
        }
        let stripped = stripShortcutSuffix(clean).lowercased()
        let secondaryLabels: Set<String> = [
            "取消", "cancel", "拒绝", "deny", "不允许", "don't allow", "dont allow",
            "停止", "stop", "不，谢谢", "不用了", "no thanks", "no, thanks",
            "以后再说", "稍后", "not now", "later", "关闭", "close",
            "忽略", "dismiss", "中止", "abort", "返回", "go back",
            "管理失败备份提醒", "管理提醒", "manage alerts", "manage alerts for failed backups",
            "更改设置", "open settings"
        ]
        return secondaryLabels.contains(stripped)
    }

    /// 判断任意窗口标题是否匹配目标会话名（兼容 "Gemini - <会话>" / "Gemini — <会话>" / 纯标题）
    static func windowTitleMatchesConversation(convTitle: String, windowTitles: [String]) -> Bool {
        let target = convTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !target.isEmpty else { return false }
        for wt in windowTitles {
            let low = normalizeText(wt).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if low == target || low.hasSuffix(" - \(target)") || low.hasSuffix(" — \(target)") {
                return true
            }
        }
        return false
    }

    /// 激活侧边栏对话条目：优先 AXPress；针对 SwiftUI NSOutlineView 实际切换成功但返回 -25205/-25204 的场景，通过窗口标题与行选中态二次核实是否已生效，避免误判失败引发来回抢切
    static func activateSidebarItem(
        _ element: AXUIElement,
        expectedTitle: String? = nil,
        windowTitlesProvider: (() -> [String])? = nil
    ) -> AXError {
        let beforeTitles = windowTitlesProvider?() ?? []
        let beforeAlreadyMatchedExpected = expectedTitle.map {
            !$0.isEmpty && windowTitleMatchesConversation(convTitle: $0, windowTitles: beforeTitles)
        } ?? false

        var rowElem: AXUIElement? = nil
        var outlineElem: AXUIElement? = nil
        var resolvedAncestors = false
        func ensureAncestors() {
            guard !resolvedAncestors else { return }
            resolvedAncestors = true
            var cur: AXUIElement? = elementAttr(element, kAXParentAttribute)
            var hops = 0
            while let parent = cur, hops < 6 {
                let r = role(parent)
                if r == "AXRow" && rowElem == nil {
                    rowElem = parent
                } else if r == "AXOutline" {
                    outlineElem = parent
                    break
                } else if r == "AXScrollArea" || r == "AXWindow" {
                    break
                }
                cur = elementAttr(parent, kAXParentAttribute)
                hops += 1
            }
        }

        func didSwitchEffectively(maxWaitChecks: Int) -> Bool {
            for attempt in 0..<max(1, maxWaitChecks) {
                if attempt > 0 {
                    usleep(80_000)
                }
                if let titles = windowTitlesProvider?() {
                    if let exp = expectedTitle, !exp.isEmpty, !beforeAlreadyMatchedExpected {
                        if windowTitleMatchesConversation(convTitle: exp, windowTitles: titles) {
                            return true
                        }
                    } else if !beforeTitles.isEmpty && !titles.isEmpty && titles != beforeTitles {
                        return true
                    }
                }
                if let row = rowElem, boolAttr(row, kAXSelectedAttribute) == true {
                    return true
                }
            }
            return false
        }

        let err = AXUIElementPerformAction(element, kAXPressAction as CFString)
        if err == .success { return .success }

        // SwiftUI 侧边栏在视图重建或主线程繁忙时经常「已实际切页，但 AXPress 返回 -25205/-25204」
        ensureAncestors()
        if didSwitchEffectively(maxWaitChecks: 4) {
            return .success
        }

        if let row = rowElem {
            if AXUIElementSetAttributeValue(row, kAXSelectedAttribute as CFString, kCFBooleanTrue) == .success ||
               didSwitchEffectively(maxWaitChecks: 2) {
                return .success
            }
            if let outline = outlineElem {
                if AXUIElementSetAttributeValue(outline, kAXSelectedRowsAttribute as CFString, [row] as CFArray) == .success ||
                   didSwitchEffectively(maxWaitChecks: 2) {
                    return .success
                }
            }
            if AXUIElementPerformAction(row, kAXPressAction as CFString) == .success ||
               didSwitchEffectively(maxWaitChecks: 3) {
                return .success
            }
        }
        return err
    }

    /// 判断按钮是否为 Gemini 侧边栏折叠/展开按钮（支持中英文全部官方无障碍标签）
    static func isSidebarToggleButton(identifier: String, description: String, title: String) -> Bool {
        if identifier == "sidebar_toggle" { return true }
        let combined = normalizeText(!description.isEmpty ? description : title).lowercased()
        guard !combined.isEmpty else { return false }
        let matches = [
            "toggle sidebar", "show sidebar", "hide sidebar", "close sidebar", "open sidebar", "expand sidebar",
            "打开/关闭边栏", "显示边栏", "隐藏边栏", "关闭边栏", "展开边栏", "打开边栏"
        ]
        return matches.contains { combined.contains($0) }
    }

    /// 判断聊天区文本是否为 Gemini 异常/中断/配额耗尽横幅（中英文官方模板，只提醒不点重试）
    static func isChatErrorBanner(_ rawText: String) -> Bool {
        let clean = normalizeText(SecurityPolicy.normalizeQuotes(rawText))
        guard !clean.isEmpty, clean.count <= 140 else { return false }
        let low = clean.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".。!！"))
        let exactMatches: Set<String> = [
            "something went wrong",
            "sorry, something went wrong",
            "something went wrong. try again",
            "something went wrong. please try again",
            "出了点问题",
            "抱歉，出了点问题",
            "出了点问题。请重试",
            "无法连接。请重试"
        ]
        if exactMatches.contains(low) { return true }
        let containsMatches = [
            "your connection was interrupted",
            "an error occurred",
            "network error. please check your connection",
            "too many requests. please try again later",
            "you've reached your current usage limit",
            "you've reached your usage limit",
            "your task couldn't be completed",
            "unable to connect to server",
            "连接已中断，请重试",
            "网络连接已中断",
            "网络连接错误",
            "网络连接失败",
            "出现错误，请重试",
            "提交的请求数量过多",
            "已达到当前用量限额",
            "任务无法完成",
            "无法关联服务器"
        ]
        return containsMatches.contains { low.contains($0) }
    }

    /// 解析任意侧边栏会话条目（中英文全兼容：返回 cleanTitle + 是否带红旗 + 是否报错标题 + 是否正在进行中 + 是否蓝点准备就绪）
    static func parseSidebarConversation(identifier: String, description: String, title: String) -> (title: String, isFlagged: Bool, isError: Bool, isInProgress: Bool, isReady: Bool)? {
        guard identifier.hasPrefix("sidebar.conversation.") else { return nil }
        let raw = normalizeText(!description.isEmpty ? description : title)
        guard !raw.isEmpty else { return nil }

        var matchedFlag = false
        var matchedInProgress = false
        var matchedReady = false

        var cleanTitle = raw

        // 1) 剥离前置选中标记（selected: / 已选中 / 已选择）与前置待输入标记（needs input: / 需要输入内容:）
        let leadingSelectedPattern = #"(?i)^(?:selected\s*[:：,，]\s*|selected\s+|(?:已选中|已选择)(?:\s*[:：,，]\s*|\s+|(?=[“"「])))"#
        cleanTitle = cleanTitle.replacingOccurrences(of: leadingSelectedPattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let leadingFlagPattern = #"(?i)^(?:needs\s+input|需要输入内容)\s*[:：]\s*"#
        if cleanTitle.range(of: leadingFlagPattern, options: .regularExpression) != nil {
            matchedFlag = true
            cleanTitle = cleanTitle.replacingOccurrences(of: leadingFlagPattern, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // 2) 仅从末尾迭代剥离侧边栏状态徽章后缀与外层成对引号，避免把会话标题中间的普通词语误判成状态徽章
        enum TrailingBadgeKind {
            case flag
            case inProgress
            case ready
            case meta
        }
        let trailingBadgePatterns: [(kind: TrailingBadgeKind, pattern: String)] = [
            (.flag, #"(?i)\s*[，,]\s*(?:needs\s+(?:your\s+)?attention|requires\s+attention|attention\s+needed|awaiting\s+approval|waiting\s+for\s+approval|waiting\s+for\s+input|needs\s+input|action\s+required)$"#),
            (.flag, #"\s*[，,]\s*(?:需要注意|需要您的注意|需要你处理|等待批准|正在等待批准|等待输入|正在等待输入|需要输入内容|需要确认)$"#),
            (.inProgress, #"(?i)\s*[，,]\s*(?:进行中|正在进行|in\s+progress)$"#),
            (.ready, #"(?i)\s*[，,]\s*(?:准备就绪|已就绪|ready|unread|未读)$"#),
            (.meta, #"(?i)\s*[，,]\s*(?:pinned|on\s+this\s+mac|selected)$"#),
            (.meta, #"\s*[，,]\s*(?:已固定|在此\s*mac\s*上|已选中|已选择)$"#)
        ]

        let quotePairs: [(Character, Character)] = [("“", "”"), ("\"", "\""), ("「", "」")]
        var changed = true
        var guardLoop = 0
        while changed && guardLoop < 8 {
            changed = false
            guardLoop += 1
            for item in trailingBadgePatterns {
                if cleanTitle.range(of: item.pattern, options: .regularExpression) != nil {
                    let next = cleanTitle.replacingOccurrences(of: item.pattern, with: "", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if next != cleanTitle {
                        switch item.kind {
                        case .flag: matchedFlag = true
                        case .inProgress: matchedInProgress = true
                        case .ready: matchedReady = true
                        case .meta: break
                        }
                        cleanTitle = next
                        changed = true
                    }
                }
            }
            for (l, r) in quotePairs {
                if cleanTitle.first == l && cleanTitle.last == r && cleanTitle.count >= 2 {
                    cleanTitle = String(cleanTitle.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                    changed = true
                }
            }
        }
        let finalTitle = cleanTitle.isEmpty ? raw : cleanTitle
        let low = SecurityPolicy.normalizeQuotes(finalTitle).lowercased()
        let isError =
            low.contains("something went wrong") ||
            low.contains("error occurred") ||
            low.contains("error message") ||
            low.contains("couldn't be completed") ||
            low.contains("task failed") ||
            low.contains("出了点问题") ||
            low.contains("发生错误") ||
            low.contains("出错了") ||
            low.contains("任务无法完成")
        return (finalTitle, matchedFlag, isError, matchedInProgress, matchedReady)
    }

    /// 判断按钮是否为 Gemini 侧边栏带红色旗帜（需要批准/需要注意）的会话，返回清理后的会话标题
    static func parseFlaggedConversationTitle(identifier: String, description: String, title: String) -> String? {
        guard let parsed = parseSidebarConversation(identifier: identifier, description: description, title: title),
              parsed.isFlagged else { return nil }
        return parsed.title
    }

    /// 尝试把指定 AXScrollArea 滚动到底部（不移动鼠标，直接设置垂直 AXScrollBar 的 AXValue=1.0）
    @discardableResult
    static func scrollAreaToBottom(_ scrollArea: AXUIElement) -> Bool {
        let kids = elementsAttr(scrollArea, kAXChildrenAttribute)
        for child in kids {
            if role(child) == "AXScrollBar" {
                let orient = stringAttr(child, kAXOrientationAttribute) ?? ""
                var isVertical = orient == "AXVerticalOrientation"
                if !isVertical, let f = frame(child), f.height > f.width {
                    isVertical = true
                }
                if isVertical {
                    let curVal = (copyAttribute(child, kAXValueAttribute) as? NSNumber)?.doubleValue ?? 0.0
                    if curVal < 0.98 {
                        let err = AXUIElementSetAttributeValue(child, kAXValueAttribute as CFString, NSNumber(value: 1.0))
                        return err == .success
                    }
                }
            }
        }
        return false
    }

    static func prioritizedChildren(from snap: NodeSnapshot, forceFullTailForScroll: Bool = false) -> [AXUIElement] {
        var result: [AXUIElement] = []
        var seen = Set<AXElementBox>()

        for s in snap.sheets {
            let b = AXElementBox(element: s)
            if !seen.contains(b) {
                seen.insert(b)
                result.append(s)
            }
        }

        let isScrollContainer = (
            snap.role == "AXScrollArea" || snap.role == "AXList" ||
            snap.role == "AXTable" || snap.role == "AXOutline"
        )
        let baseKids: [AXUIElement]
        if forceFullTailForScroll && snap.role == "AXScrollArea" {
            // 刚切入红旗会话且首轮未见按钮时，直接查 AXChildren 覆盖可能滚出视口的底部确认卡片
            baseKids = snap.children
        } else {
            baseKids = (isScrollContainer && !snap.visibleChildren.isEmpty) ? snap.visibleChildren : snap.children
        }

        // 侧边栏 AXOutline 正序读最新对话；AXSplitGroup 与主聊天区倒序扫描，确保优先命中主聊天区底部审批卡片（避免高负载下被侧边栏吃满时间预算而饿死点击）
        let orderedKids: [AXUIElement] = (snap.role == "AXOutline") ? baseKids : Array(baseKids.reversed())
        for c in orderedKids {
            let b = AXElementBox(element: c)
            if !seen.contains(b) {
                seen.insert(b)
                result.append(c)
            }
        }
        return result
    }

    static func resolvedButtonLabel(_ button: AXUIElement, snap: NodeSnapshot? = nil) -> (label: String, source: String) {
        let t = normalizeText(snap?.title ?? title(button))
        if !t.isEmpty { return (t, "AXTitle") }

        let d = normalizeText(snap?.desc ?? desc(button))
        if !d.isEmpty { return (d, "AXDescription") }

        let v = normalizeText(snap?.value ?? valueText(button))
        if !v.isEmpty { return (v, "AXValue") }

        if let titleUI = elementAttr(button, kAXTitleUIElementAttribute) {
            let tv = normalizeText(valueText(titleUI).isEmpty ? title(titleUI) : valueText(titleUI))
            if !tv.isEmpty { return (tv, "AXTitleUIElement") }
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
                if s.role == "AXStaticText" {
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
                let kids = snap?.children ?? elementsAttr(el, kAXChildrenAttribute)
                for c in kids {
                    walk(c, depth: 1)
                    if count >= 24 { break }
                }
            }
        }
        walk(button, depth: 0)
        let combined = normalizeText(childParts.joined(separator: " "))
        if !combined.isEmpty { return (combined, "child:AXStaticText") }
        return ("", "none")
    }

    static func resolveClickableAncestor(from textElement: AXUIElement) -> (element: AXUIElement, role: String)? {
        if actionNames(textElement).contains(kAXPressAction as String) {
            return (textElement, "AXStaticText")
        }
        var current: AXUIElement? = elementAttr(textElement, kAXParentAttribute)
        var depth = 0
        while let parent = current, depth < 4 {
            let r = role(parent)
            if r == "AXWindow" || r == "AXApplication" || r == "AXScrollArea" || r == "AXSplitGroup" || r == "AXWebArea" {
                break
            }
            if DIRECT_BUTTON_ROLES.contains(r) {
                return (parent, r)
            }
            if r == "AXGroup" {
                let actions = actionNames(parent)
                if actions.contains(kAXPressAction as String) {
                    let kids = elementsAttr(parent, kAXChildrenAttribute)
                    if kids.count <= 8 {
                        return (parent, r)
                    }
                }
            }
            current = elementAttr(parent, kAXParentAttribute)
            depth += 1
        }
        return nil
    }

    private struct ContainerScan {
        let nonButton: [String]
        let all: [String]
        let visitedNodes: Int
        let totalNonButtonChars: Int
        let hasSecureField: Bool
        let hasEditableTextField: Bool
        let hitLimit: Bool
        let hasCollapsedDisclosure: Bool
        let hasSiblingCancelButton: Bool
    }

    /// 结构化提取按钮所在的语义父容器（仅限确认卡片 / Dialog，严禁跨入整窗或整段历史回答），保留完整文本并做转义解码与截断检测
    static func extractParentContext(for button: AXUIElement) -> ParentContext {
        var windowTitle = ""
        if let win = elementAttr(button, kAXWindowAttribute) {
            windowTitle = normalizeText(title(win), maxLength: 160)
        }

        var ancestors: [(element: AXUIElement, role: String, subrole: String, roleDesc: String, label: String)] = []
        var cur: AXUIElement? = elementAttr(button, kAXParentAttribute)
        while let parent = cur, ancestors.count < 8 {
            let r = role(parent)
            if r == "AXApplication" { break }
            let sr = subrole(parent)
            let rd = roleDesc(parent).lowercased()
            let lbl = normalizeText(!desc(parent).isEmpty ? desc(parent) : title(parent))
            ancestors.append((parent, r, sr, rd, lbl))
            if r == "AXToolbar" || r == "AXRow" || r == "AXCell" || r == "AXWindow" || r == "AXWebArea" || r == "AXSplitGroup" || r == "AXScrollArea" {
                break
            }
            cur = elementAttr(parent, kAXParentAttribute)
        }

        let insideToolbar = ancestors.contains { a in
            a.role == "AXToolbar" || a.role == "AXTabGroup" || a.subrole == "AXTabButton"
        }
        let insideTurnNavigation = ancestors.contains { a in
            let low = a.label.lowercased()
            return low.contains("对话轮次导航") || low.contains("turn navigation") || low.contains("conversation turn")
        }
        let dialogAncestor = ancestors.first { a in
            a.role == "AXSheet" || a.role == "AXPopover" ||
            a.subrole == "AXDialog" || a.subrole == "AXApplicationDialog" || a.subrole == "AXSystemDialog" || a.subrole == "AXAlert" ||
            a.roleDesc.contains("dialog") || a.roleDesc.contains("alert") || a.roleDesc.contains("popover") || a.roleDesc.contains("sheet")
        }
        let insideDialogOrSheet = (dialogAncestor != nil)

        var bestScan: ContainerScan? = nil

        if insideToolbar || insideTurnNavigation {
            bestScan = nil
        } else if let dialog = dialogAncestor {
            bestScan = collectContainerTexts(from: dialog.element, maxDepth: 6, maxNodes: 220, maxChars: 64000, excludingButton: button)
        } else {
            for a in ancestors {
                // 严禁把整扇窗口、分栏容器、主滚动区或网页根容器当成单个按钮的卡片上下文
                if a.role == "AXWindow" || a.role == "AXWebArea" || a.role == "AXSplitGroup" || a.role == "AXScrollArea" || a.role == "AXToolbar" {
                    break
                }
                let probe = collectContainerTexts(from: a.element, maxDepth: 5, maxNodes: 180, maxChars: 64000, excludingButton: button)
                if !probe.nonButton.isEmpty && probe.visitedNodes < 180 {
                    bestScan = probe
                    // 一旦定位到具备完整说明文本的最小确认卡片容器，立即停止上爬，避免吞入同轮 AI 正文（AXRow/AXHostingView）导致误报
                    if !a.label.isEmpty || probe.nonButton.count >= 2 || probe.totalNonButtonChars >= 20 || a.role == "AXRow" || a.role == "AXCell" {
                        break
                    }
                } else if bestScan == nil && probe.visitedNodes < 180 {
                    bestScan = probe
                } else if probe.visitedNodes >= 180 {
                    if bestScan == nil || (bestScan?.nonButton.isEmpty ?? true) {
                        bestScan = probe
                    }
                    break
                }
                if a.role == "AXRow" || a.role == "AXCell" {
                    break
                }
            }
        }

        let finalScan = bestScan ?? ContainerScan(
            nonButton: [],
            all: [],
            visitedNodes: 0,
            totalNonButtonChars: 0,
            hasSecureField: false,
            hasEditableTextField: false,
            hitLimit: false,
            hasCollapsedDisclosure: false,
            hasSiblingCancelButton: false
        )

        // 原始未截断卡片文本（不包含窗口标题，避免窗口标题误报污染）
        let rawNonButtonJoined = finalScan.nonButton.joined(separator: "\n")
        let decodedCardText = TextAnalyzer.decodeUnicodeEscapes(rawNonButtonJoined)
        let toolName = TextAnalyzer.extractToolName(from: decodedCardText)

        // 检测 UI 是否存在截断或折叠隐藏参数（区分真实 UI 省略号与 Python 代码中的 `...` 字面量）
        let hasEllipsisTruncation = finalScan.nonButton.contains { seg in
            seg.hasSuffix("…") || seg.contains("...(truncated)") || (seg.count > 80 && seg.hasSuffix("..."))
        }
        let appearsTruncated = finalScan.hitLimit || hasEllipsisTruncation || finalScan.hasCollapsedDisclosure

        var logParts: [String] = []
        if !windowTitle.isEmpty { logParts.append("[Window: \(windowTitle)]") }
        if let tn = toolName { logParts.append("[Tool: \(tn)]") }
        logParts.append(contentsOf: finalScan.all.map { TextAnalyzer.decodeUnicodeEscapes($0) })

        return ParentContext(
            windowTitle: windowTitle,
            toolName: toolName,
            nonButtonText: normalizeText(decodedCardText, maxLength: 64000),
            rawCardText: rawNonButtonJoined,
            decodedCardText: decodedCardText,
            displayTextForLog: normalizeText(logParts.joined(separator: " | "), maxLength: 360),
            hasSecureField: finalScan.hasSecureField,
            hasEditableTextField: finalScan.hasEditableTextField,
            appearsTruncated: appearsTruncated,
            hasCollapsedDisclosure: finalScan.hasCollapsedDisclosure,
            insideToolbar: insideToolbar,
            insideDialogOrSheet: insideDialogOrSheet,
            insideTurnNavigation: insideTurnNavigation,
            hasSiblingCancelOrSecondaryButton: finalScan.hasSiblingCancelButton
        )
    }

    private static func collectContainerTexts(
        from root: AXUIElement,
        maxDepth: Int,
        maxNodes: Int,
        maxChars: Int,
        excludingButton: AXUIElement? = nil
    ) -> ContainerScan {
        var nonButton: [String] = []
        var all: [String] = []
        var seen = Set<String>()
        var visited = Set<AXElementBox>()
        var nodeCount = 0
        var totalChars = 0
        var totalNonButtonChars = 0
        var hasSecureField = false
        var hasEditableTextField = false
        var hitLimit = false
        var hasCollapsedDisclosure = false
        var hasSiblingCancelButton = false

        func add(_ raw: String, isButton: Bool) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !seen.contains(trimmed) else { return }
            seen.insert(trimmed)
            if isButton {
                all.append("Btn(\(normalizeText(trimmed, maxLength: 80)))")
            } else {
                nonButton.append(trimmed)
                all.append(trimmed)
                totalNonButtonChars += trimmed.count
            }
            totalChars += trimmed.count
        }

        func dfs(_ elem: AXUIElement, depth: Int) {
            if nodeCount >= maxNodes || totalChars >= maxChars {
                hitLimit = true
                return
            }
            guard depth <= maxDepth else { return }
            let box = AXElementBox(element: elem)
            guard !visited.contains(box) else { return }
            visited.insert(box)
            nodeCount += 1

            var values: CFArray?
            let err = AXUIElementCopyMultipleAttributeValues(
                elem,
                contextScanAttrs,
                AXCopyMultipleAttributeOptions(rawValue: 0),
                &values
            )
            let r: String
            let sr: String
            let t: String
            let d: String
            let v: String
            let expandedRaw: AnyObject?
            let kids: [AXUIElement]
            if err == .success, let arr = values as? [AnyObject], arr.count == 7 {
                r = extractString(arr[0])
                sr = extractString(arr[1])
                t = extractString(arr[2])
                d = extractString(arr[3])
                v = extractString(arr[4])
                expandedRaw = arr[5]
                kids = extractElements(arr[6])
            } else {
                r = role(elem)
                sr = ""
                t = title(elem)
                d = desc(elem)
                v = valueText(elem)
                expandedRaw = nil
                kids = elementsAttr(elem, kAXChildrenAttribute)
            }

            if sr == "AXSecureTextField" || r == "AXSecureTextField" {
                hasSecureField = true
                return
            }

            // 检测折叠详情面板（如 AXDisclosureTriangle / Details 处于未展开状态）
            if r == "AXDisclosureTriangle" || sr == "AXDisclosureTriangle" {
                if let num = expandedRaw as? NSNumber, !num.boolValue {
                    hasCollapsedDisclosure = true
                }
            }

            if r == "AXTextField" {
                hasEditableTextField = true
            }

            if r == "AXStaticText" || r == "AXTextArea" || r == "AXTextField" || r == "AXHeading" {
                add(v, isButton: false)
                add(t, isButton: false)
                add(d, isButton: false)
            } else if r == "AXGroup" || r == "AXSheet" || r == "AXWebArea" || r == "AXScrollArea" {
                add(t, isButton: false)
                add(d, isButton: false)
            } else if DIRECT_BUTTON_ROLES.contains(r) {
                let lbl = !t.isEmpty ? t : (!d.isEmpty ? d : v)
                let isExcludedSelf = (excludingButton != nil && CFEqual(elem, excludingButton!))
                if !lbl.isEmpty {
                    add(lbl, isButton: true)
                    if !isExcludedSelf && isSecondaryOrCancelButtonLabel(lbl) {
                        hasSiblingCancelButton = true
                    }
                    let lowBtn = normalizeText(lbl).lowercased()
                    if lowBtn == "show details" || lowBtn == "see more" || lowBtn == "more details" ||
                       lowBtn == "show more" || lowBtn == "show more…" || lowBtn == "show more..." ||
                       lowBtn == "展开" || lowBtn == "更多详情" || lowBtn == "显示更多" || lowBtn == "显示更多…" {
                        hasCollapsedDisclosure = true
                    }
                }
                return
            }

            if depth < maxDepth {
                for child in kids {
                    dfs(child, depth: depth + 1)
                    if nodeCount >= maxNodes || totalChars >= maxChars {
                        hitLimit = true
                        break
                    }
                }
            }
        }

        dfs(root, depth: 0)
        return ContainerScan(
            nonButton: nonButton,
            all: all,
            visitedNodes: nodeCount,
            totalNonButtonChars: totalNonButtonChars,
            hasSecureField: hasSecureField,
            hasEditableTextField: hasEditableTextField,
            hitLimit: hitLimit,
            hasCollapsedDisclosure: hasCollapsedDisclosure,
            hasSiblingCancelButton: hasSiblingCancelButton
        )
    }
}
