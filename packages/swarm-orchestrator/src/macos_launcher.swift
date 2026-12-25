import Cocoa
import ApplicationServices
import CoreAudio
import Darwin
import Foundation

// Scenario A one-shot local launcher for Gemini for Mac (com.google.GeminiMacOS).
// Hard safety invariants:
//   1. Strictly one-shot: no loops, no polling for replies, no auto-"continue".
//   2. Physically cannot interact with approval/permission dialogs or modal sheets:
//      only touches the main standard window and a strictly whitelisted AX set:
//      (a) File -> New Chat menu item (Shift+Cmd+O) / matching button
//      (b) Task mode toggle button (AXIdentifier == "chat-input-mode-assign")
//      (c) Folder picker button ("文件夹"/"Folder") -> exact project-basename/path recent item only (Esc if absent)
//      (d) Empty AXTextArea in the main standard window
//      (e) Edit -> Paste menu item (Cmd+V) owned by Gemini's PID
//      (f) Native send_button AXPress (or single Return keystroke while Gemini is frontmost)
//      (g) Post-launch conversation Rename sheet ONLY after verifying "重命名此对话"/"Rename" static title + AXTextField + Cancel/Confirm buttons
//   3. Hard cap of 15 workers per host CLI invocation (paced in waves of 2).
//   4. Preserves and restores the user's clipboard text via defer.

let GEMINI_BUNDLE_ID = "com.google.GeminiMacOS"
let KNOWN_GEMINI_BUNDLE_IDS: Set<String> = [
    "com.google.geminimacos",
    "com.custom.gemini.second",
]
let HARD_MAX_WORKERS = 15

struct WorkerSpec: Decodable {
    let name: String
    let prompt: String
}

struct LaunchRequest: Decodable {
    let workers: [WorkerSpec]
    let autoSend: Bool?
    let autoRename: Bool?
    let requireTaskMode: Bool?
    let requireFolder: Bool?
    let returnToPreviousChat: Bool?
    let projectBasename: String?
    let projectPath: String?
    let dryRun: Bool?
    let ignoreKeyboardGuard: Bool?
    let targetPid: Int32?
    let target_pid: Int32?
    let targetBundleId: String?
    let target_bundle_id: String?
    let targetAppPath: String?
    let target_app_path: String?

    var effectiveTargetPid: Int32? {
        if let p = targetPid ?? target_pid, p > 0 { return p }
        return nil
    }
    var effectiveTargetBundleId: String? {
        let s = (targetBundleId ?? target_bundle_id ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
    var effectiveTargetAppPath: String? {
        let s = (targetAppPath ?? target_app_path ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }
}

struct WorkerOutcome: Encodable {
    let name: String
    let status: String
    let taskModeConfirmed: Bool
    let connectedFolderDetected: Bool
    let pasted: Bool
    let submitted: Bool
    var renamed: Bool = false
    var conversationId: String? = nil
    let note: String?
}

struct GeminiInstanceInfo: Encodable {
    let pid: Int32
    let bundleId: String
    let appName: String
    let bundlePath: String
    let frontmost: Bool
}

struct LaunchResponse: Encodable {
    let ok: Bool
    let code: String
    let message: String
    let accessibilityTrusted: Bool
    let geminiRunning: Bool
    var geminiPid: Int32? = nil
    var geminiAppName: String? = nil
    let returnedToPreviousChat: Bool
    let results: [WorkerOutcome]
}

struct ProbeResponse: Encodable {
    let ok: Bool
    let code: String
    let accessibilityTrusted: Bool
    let geminiRunning: Bool
    let geminiPid: Int32?
    var geminiAppName: String? = nil
    var geminiInstances: [GeminiInstanceInfo]? = nil
    let mainWindowTitle: String?
    let newChatMenuFound: Bool
    let pasteMenuFound: Bool
    let taskModeButtonFound: Bool
    let taskModeSelected: Bool
    let textAreaFound: Bool
    let textAreaEmpty: Bool
    let connectedFolders: [String]
}

func emitJSON<T: Encodable>(_ value: T, exitCode: Int32 = 0) -> Never {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
        print(str)
    } else {
        print("{\"ok\":false,\"code\":\"ENCODE_ERROR\",\"message\":\"Failed to encode JSON\"}")
    }
    exit(exitCode)
}

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var val: AnyObject?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &val)
    return err == .success ? val : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String {
    return (axAttr(el, name) as? String) ?? ""
}

func axBool(_ el: AXUIElement, _ name: String) -> Bool {
    if let b = axAttr(el, name) as? Bool { return b }
    if let n = axAttr(el, name) as? Int { return n != 0 }
    return false
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    return (axAttr(el, kAXChildrenAttribute) as? [AXUIElement]) ?? []
}

func axActions(_ el: AXUIElement) -> [String] {
    var arr: CFArray?
    let err = AXUIElementCopyActionNames(el, &arr)
    guard err == .success, let list = arr as? [String] else { return [] }
    return list
}

func normalizeFsPath(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty { return "" }
    let expanded = (trimmed as NSString).expandingTildeInPath
    return (expanded as NSString).standardizingPath
}

func isProcessSandboxed() -> Bool {
    typealias SandboxCheckFn = @convention(c) (pid_t, UnsafePointer<CChar>?, Int32) -> Int32
    guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "sandbox_check") else {
        return false
    }
    let fn = unsafeBitCast(sym, to: SandboxCheckFn.self)
    return fn(getpid(), nil, 0) != 0
}

func isGeminiRunningApp(_ app: NSRunningApplication) -> Bool {
    guard app.activationPolicy == .regular, !app.isTerminated else { return false }
    let bid = (app.bundleIdentifier ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if KNOWN_GEMINI_BUNDLE_IDS.contains(bid) || bid.hasPrefix("com.custom.gemini.") {
        return true
    }
    let localized = (app.localizedName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let execName = (app.executableURL?.lastPathComponent ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let bundlePath = (app.bundleURL?.path ?? "").lowercased()
    if (localized == "gemini" || execName == "gemini") && !bundlePath.contains(".appex") && !bundlePath.contains("/helpers/") {
        return true
    }
    return false
}

func findAllGeminiApps() -> [NSRunningApplication] {
    return NSWorkspace.shared.runningApplications
        .filter { isGeminiRunningApp($0) }
        .sorted { lhs, rhs in
            let lPath = lhs.bundleURL?.path ?? ""
            let rPath = rhs.bundleURL?.path ?? ""
            if lPath != rPath { return lPath < rPath }
            return lhs.processIdentifier < rhs.processIdentifier
        }
}

func listGeminiInstancesInfo() -> [GeminiInstanceInfo] {
    return findAllGeminiApps().map { app in
        let bPath = app.bundleURL?.path ?? ""
        let aName = app.bundleURL?.lastPathComponent ?? (app.localizedName ?? "Gemini")
        return GeminiInstanceInfo(
            pid: app.processIdentifier,
            bundleId: app.bundleIdentifier ?? "",
            appName: aName,
            bundlePath: bPath,
            frontmost: app.isActive
        )
    }
}

func findGeminiApp(
    targetPid: Int32? = nil,
    targetBundleId: String? = nil,
    targetAppPath: String? = nil
) -> NSRunningApplication? {
    let all = findAllGeminiApps()
    if let pid = targetPid, pid > 0 {
        return all.first { $0.processIdentifier == pid }
    }
    if let rawPath = targetAppPath, !rawPath.isEmpty {
        let wanted = normalizeFsPath(rawPath)
        if let matched = all.first(where: { normalizeFsPath($0.bundleURL?.path ?? "") == wanted }) {
            return matched
        }
        return nil
    }
    if let rawBid = targetBundleId, !rawBid.isEmpty {
        if let matched = all.first(where: { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(rawBid) == .orderedSame }) {
            return matched
        }
        return nil
    }
    if let active = all.first(where: { $0.isActive }) {
        return active
    }
    if let primary = all.first(where: { ($0.bundleIdentifier ?? "").caseInsensitiveCompare(GEMINI_BUNDLE_ID) == .orderedSame }) {
        return primary
    }
    return all.first
}

func isGeminiFrontmost(_ expectedPid: pid_t? = nil) -> Bool {
    // Query WindowServer live via SystemWide AXFocusedApplication (avoids stale NSWorkspace cache in headless CLIs).
    let sysWide = AXUIElementCreateSystemWide()
    AXUIElementSetMessagingTimeout(sysWide, 1.0)
    var focusedObj: AnyObject?
    if AXUIElementCopyAttributeValue(sysWide, kAXFocusedApplicationAttribute as CFString, &focusedObj) == .success,
       let focusedEl = focusedObj {
        var pid: pid_t = 0
        if AXUIElementGetPid(focusedEl as! AXUIElement, &pid) == .success {
            if let wanted = expectedPid {
                return pid == wanted
            }
            if let running = NSRunningApplication(processIdentifier: pid) {
                return isGeminiRunningApp(running)
            }
        }
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.01))
    if let front = NSWorkspace.shared.frontmostApplication {
        if let wanted = expectedPid {
            return front.processIdentifier == wanted
        }
        return isGeminiRunningApp(front)
    }
    return false
}

func activateGemini(_ app: NSRunningApplication, axApp: AXUIElement) {
    // 1) Target this exact PID via AppKit + direct Accessibility frontmost + raise main window
    _ = app.activate(options: [.activateIgnoringOtherApps])
    _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    if let win = findMainStandardWindow(axApp) {
        _ = AXUIElementPerformAction(win, kAXRaiseAction as CFString)
    }
    // 2) LaunchServices activation via exact .app path when unique on disk (handles Spaces/hidden windows cleanly for both Gemini.app & Gemini-2.app)
    if let bPath = app.bundleURL?.path, !bPath.isEmpty {
        let sameBundleCount = findAllGeminiApps().filter { ($0.bundleURL?.path ?? "") == bPath }.count
        if sameBundleCount <= 1 {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            proc.arguments = [bPath]
            try? proc.run()
            proc.waitUntilExit()
        }
    }
    // 3) Re-assert exact PID activation + AX frontmost + raise main chat window
    _ = app.activate(options: [.activateIgnoringOtherApps])
    _ = AXUIElementSetAttributeValue(axApp, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
    if let chatWin = findMainStandardWindow(axApp) {
        _ = AXUIElementPerformAction(chatWin, kAXRaiseAction as CFString)
    }
}

func isChatWindow(_ win: AXUIElement) -> Bool {
    guard axString(win, kAXSubroleAttribute) == kAXStandardWindowSubrole as String else { return false }
    return findElement(win, maxDepth: 9, maxVisited: 300, reverseChildren: true, where: {
        axString($0, kAXRoleAttribute) == "AXTextArea" || axString($0, "AXIdentifier") == "sidebar_toggle"
    }) != nil
}

func findMainStandardWindow(_ axApp: AXUIElement) -> AXUIElement? {
    if let focused = axAttr(axApp, kAXFocusedWindowAttribute) {
        let win = focused as! AXUIElement
        if isChatWindow(win) { return win }
    }
    if let mainWin = axAttr(axApp, kAXMainWindowAttribute) {
        let win = mainWin as! AXUIElement
        if isChatWindow(win) { return win }
    }
    guard let wins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
    for w in wins {
        if isChatWindow(w) { return w }
    }
    return wins.first { axString($0, kAXSubroleAttribute) == kAXStandardWindowSubrole as String }
}

func findMenuItem(_ axApp: AXUIElement, cmdChar: String, cmdModifiers: Int) -> AXUIElement? {
    guard let mbObj = axAttr(axApp, kAXMenuBarAttribute) else { return nil }
    let mb = mbObj as! AXUIElement
    // File & Edit are always within the first 5 top-level menus (Apple, App, File, Edit, View).
    // Skipping later menus (like Conversation history) avoids slow IPC on long prompt titles.
    for top in axChildren(mb).prefix(5) {
        for menu in axChildren(top).prefix(1) {
            for mi in axChildren(menu).prefix(30) {
                let ch = axString(mi, "AXMenuItemCmdChar").uppercased()
                if ch != cmdChar.uppercased() { continue }
                let mod = (axAttr(mi, "AXMenuItemCmdModifiers") as? Int) ?? -1
                if mod == cmdModifiers {
                    return mi
                }
            }
        }
    }
    return nil
}

let LEAF_SKIP_ROLES: Set<String> = [
    "AXStaticText", "AXImage", "AXButton", "AXTextArea", "AXTextField",
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
    "AXScrollBar", "AXWebArea", "AXMenu", "AXMenuBar", "AXList", "AXOutline", "AXTable"
]

func findElement(_ root: AXUIElement, maxDepth: Int = 10, maxVisited: Int = 400, reverseChildren: Bool = false, where predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (node, depth) = stack.popLast() {
        visited += 1
        if visited > maxVisited { break }
        if predicate(node) { return node }
        if depth >= maxDepth { continue }
        if depth > 0 {
            let role = axString(node, kAXRoleAttribute)
            if LEAF_SKIP_ROLES.contains(role) { continue }
        }
        let children = axChildren(node)
        let capped = children.count > 25
            ? (reverseChildren ? Array(children.suffix(25)) : Array(children.prefix(25)))
            : children
        // Pushing in forward order makes popLast() inspect tail children (composer bar) first!
        if reverseChildren {
            for child in capped {
                stack.append((child, depth + 1))
            }
        } else {
            for child in capped.reversed() {
                stack.append((child, depth + 1))
            }
        }
    }
    return nil
}

func collectElements(_ root: AXUIElement, maxDepth: Int = 10, maxVisited: Int = 400, limit: Int = 30, reverseChildren: Bool = true, where predicate: (AXUIElement) -> Bool) -> [AXUIElement] {
    var out: [AXUIElement] = []
    var stack: [(AXUIElement, Int)] = [(root, 0)]
    var visited = 0
    while let (node, depth) = stack.popLast() {
        visited += 1
        if visited > maxVisited || out.count >= limit { break }
        if predicate(node) { out.append(node) }
        if depth >= maxDepth { continue }
        if depth > 0 {
            let role = axString(node, kAXRoleAttribute)
            if LEAF_SKIP_ROLES.contains(role) { continue }
        }
        let children = axChildren(node)
        let capped = children.count > 25
            ? (reverseChildren ? Array(children.suffix(25)) : Array(children.prefix(25)))
            : children
        if reverseChildren {
            for child in capped {
                stack.append((child, depth + 1))
            }
        } else {
            for child in capped.reversed() {
                stack.append((child, depth + 1))
            }
        }
    }
    return out
}

func findTaskModeButton(_ win: AXUIElement) -> AXUIElement? {
    return findElement(win, maxDepth: 9, maxVisited: 350, reverseChildren: true) {
        axString($0, "AXIdentifier") == "chat-input-mode-assign"
    }
}

func findTextArea(_ win: AXUIElement) -> AXUIElement? {
    return findElement(win, maxDepth: 9, maxVisited: 350, reverseChildren: true) {
        axString($0, kAXRoleAttribute) == "AXTextArea"
    }
}

func findNewChatButton(_ win: AXUIElement) -> AXUIElement? {
    return findElement(win, maxDepth: 8, maxVisited: 250, reverseChildren: false) {
        guard axString($0, kAXRoleAttribute) == "AXButton" else { return false }
        let help = axString($0, kAXHelpAttribute)
        let desc = axString($0, kAXDescriptionAttribute)
        return help.contains("⇧⌘O") || desc == "发起新对话" || desc.lowercased() == "new chat"
    }
}

struct SidebarButtonInfo {
    let element: AXUIElement
    let id: String
    let rawDesc: String
    let cleanTitle: String
    let isSelected: Bool
    let isInProgress: Bool
    let isPinned: Bool
    let index: Int
}

func cleanSidebarConversationTitle(_ rawText: String) -> String {
    var s = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefixPatterns = [
        #"(?i)^(?:selected|已选中|已选择)\s*[:：]\s*"#,
        #"(?i)^(?:needs\s+input|需要输入内容)\s*[:：]\s*"#
    ]
    for p in prefixPatterns {
        s = s.replacingOccurrences(of: p, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    let suffixPatterns = [
        #"(?i)\s*[，,]\s*(?:needs\s+(?:your\s+)?attention|requires\s+attention|attention\s+needed|awaiting\s+approval|needs\s+input)(?:\s*[，,].*)?$"#,
        #"\s*[，,]\s*(?:需要注意|需要您的注意|需要你处理|等待批准|等待输入|需要输入内容)(?:\s*[，,].*)?$"#,
        #"(?i)\s*[，,]\s*(?:pinned|on\s+this\s+mac|in\s+progress|ready|unread)$"#,
        #"\s*[，,]\s*(?:已固定|进行中|正在进行|准备就绪|已就绪|未读)$"#
    ]
    let quotePairs: [(Character, Character)] = [("“", "”"), ("\"", "\""), ("「", "」")]
    var changed = true
    var guardLoop = 0
    while changed && guardLoop < 6 {
        changed = false
        guardLoop += 1
        for p in suffixPatterns {
            let next = s.replacingOccurrences(of: p, with: "", options: .regularExpression).trimmingCharacters(in: .whitespacesAndNewlines)
            if next != s {
                s = next
                changed = true
            }
        }
        for (l, r) in quotePairs {
            if s.first == l && s.last == r && s.count >= 2 {
                s = String(s.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
            }
        }
    }
    return s
}

func looksLikeHistoricalWorkerTitle(_ cleanTitle: String, currentWorkerName: String) -> Bool {
    let t = cleanTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !t.isEmpty else { return false }
    let cur = currentWorkerName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if t == cur { return false }
    // A brand-new un-renamed Gemini chat auto-titles from the prompt prose, never as another worker's "<board>-w<N>" name.
    if t.range(of: #"^.+-(?:w|worker)\d{1,3}$"#, options: .regularExpression) != nil {
        return true
    }
    return false
}

func collectSidebarButtonInfos(_ win: AXUIElement, limit: Int = 55, preferVisible: Bool = true) -> [SidebarButtonInfo] {
    // Sidebar conversations live inside AXOutline -> AXRow -> AXCell -> AXButton("sidebar.conversation.*").
    // Prefer kAXVisibleRowsAttribute when scanning top visible chats to avoid SwiftUI List offscreen row churn.
    let skipForSidebar: Set<String> = [
        "AXStaticText", "AXImage", "AXButton", "AXTextArea", "AXTextField",
        "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
        "AXScrollBar", "AXWebArea", "AXMenu", "AXMenuBar", "AXTable"
    ]
    var out: [SidebarButtonInfo] = []
    var seenIds: Set<String> = []
    var selectedRows: [AXUIElement] = []
    var stack: [(AXUIElement, Int, Bool)] = [(win, 0, false)]
    var visited = 0
    let maxVisited = max(950, limit * 16)
    let outlineCap = max(limit + 15, 70)

    while let (node, depth, insideSelectedRow) = stack.popLast() {
        visited += 1
        if visited > maxVisited || out.count >= limit { break }
        let id = axString(node, "AXIdentifier")
        if id.hasPrefix("sidebar.conversation.") {
            if !seenIds.contains(id) {
                seenIds.insert(id)
                let desc = axString(node, kAXDescriptionAttribute)
                let title = axString(node, kAXTitleAttribute)
                let rawText = desc.isEmpty ? title : desc
                let rawLow = rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let isSelected = insideSelectedRow ||
                    axBool(node, kAXSelectedAttribute) ||
                    rawLow.hasPrefix("selected:") ||
                    rawLow.hasPrefix("已选中") ||
                    rawLow.hasPrefix("已选择")
                let isInProgress = rawText.range(
                    of: #"(?i)[，,]\s*(?:进行中|正在进行|in\s+progress)(?:$|[，,:：])"#,
                    options: .regularExpression
                ) != nil
                let isPinned = rawText.range(
                    of: #"(?i)[，,]\s*(?:pinned|已固定)(?:$|[，,:：])"#,
                    options: .regularExpression
                ) != nil
                let clean = cleanSidebarConversationTitle(rawText)
                out.append(SidebarButtonInfo(
                    element: node,
                    id: id,
                    rawDesc: rawText,
                    cleanTitle: clean,
                    isSelected: isSelected,
                    isInProgress: isInProgress,
                    isPinned: isPinned,
                    index: out.count
                ))
            }
            continue
        }
        if depth >= 10 { continue }
        let role = axString(node, kAXRoleAttribute)
        if depth > 0 && skipForSidebar.contains(role) { continue }
        if role == "AXOutline" {
            if let sel = axAttr(node, kAXSelectedRowsAttribute) as? [AXUIElement] {
                selectedRows = sel
            }
        }
        let nextSelectedRow: Bool = {
            if insideSelectedRow { return true }
            if role == "AXRow" {
                if selectedRows.contains(where: { CFEqual($0, node) }) { return true }
                if selectedRows.isEmpty && axBool(node, kAXSelectedAttribute) { return true }
            }
            return false
        }()
        let children: [AXUIElement]
        if role == "AXOutline" {
            if preferVisible, let vis = axAttr(node, kAXVisibleRowsAttribute) as? [AXUIElement], !vis.isEmpty {
                children = vis
            } else if let rows = axAttr(node, kAXRowsAttribute) as? [AXUIElement], !rows.isEmpty {
                children = rows
            } else {
                children = axChildren(node)
            }
        } else {
            children = axChildren(node)
        }
        let cap = (role == "AXOutline" || role == "AXList") ? outlineCap : 25
        for c in children.prefix(cap).reversed() {
            stack.append((c, depth + 1, nextSelectedRow))
        }
    }
    return out
}

func collectSidebarConversationButtons(_ win: AXUIElement, limit: Int = 55) -> [AXUIElement] {
    return collectSidebarButtonInfos(win, limit: limit).map { $0.element }
}

func listSidebarConversationIds(_ win: AXUIElement) -> [String] {
    return collectSidebarButtonInfos(win, limit: 80, preferVisible: true).map { $0.id }
}

func findSidebarConversationButton(_ win: AXUIElement, id targetId: String) -> AXUIElement? {
    if let hit = collectSidebarButtonInfos(win, limit: 50, preferVisible: true).first(where: { $0.id == targetId })?.element {
        return hit
    }
    return collectSidebarButtonInfos(win, limit: 120, preferVisible: false).first { $0.id == targetId }?.element
}

func findSelectedSidebarConversationId(_ win: AXUIElement) -> String? {
    return collectSidebarButtonInfos(win, limit: 60).first { $0.isSelected }?.id
}

func findNewSidebarConversationId(
    _ axApp: AXUIElement,
    excluding existing: Set<String>,
    knownTitles: Set<String> = [],
    workerName: String = ""
) -> String? {
    guard let win = findMainStandardWindow(axApp) else { return nil }
    let items = collectSidebarButtonInfos(win, limit: 40)
    guard !items.isEmpty else { return nil }

    // 1) Highest confidence: explicitly selected new row (not in pre-submit knownSidebarIds, not an old unrelated worker)
    if let sel = items.first(where: { item in
        item.isSelected &&
        !item.id.isEmpty &&
        !existing.contains(item.id) &&
        !item.isPinned &&
        !looksLikeHistoricalWorkerTitle(item.cleanTitle, currentWorkerName: workerName)
    }) {
        return sel.id
    }

    // 1b) Top-most selected row (index <= 3) when streaming/selected and genuinely new
    if let topSel = items.prefix(4).first(where: { item in
        !item.id.isEmpty &&
        !existing.contains(item.id) &&
        !item.isPinned &&
        (item.isSelected || item.isInProgress) &&
        !looksLikeHistoricalWorkerTitle(item.cleanTitle, currentWorkerName: workerName)
    }) {
        return topSel.id
    }

    // 2) Fallback when SwiftUI doesn't expose isSelected on the freshly created row:
    //    ONLY accept a candidate at the very top of the sidebar (index <= 2 or first unpinned row)
    //    AND (isInProgress == true OR its title is non-empty, not in knownTitles, and not another board's worker title).
    //    NEVER bind an arbitrary unselected historical conversation deeper in the sidebar!
    var unpinnedRank = 0
    for item in items {
        if item.isPinned { continue }
        let curRank = unpinnedRank
        unpinnedRank += 1
        guard item.index <= 2 || curRank == 0 else { break }
        guard !item.id.isEmpty, !existing.contains(item.id) else { continue }
        guard !looksLikeHistoricalWorkerTitle(item.cleanTitle, currentWorkerName: workerName) else { continue }
        let titleLow = item.cleanTitle.lowercased()
        let titleIsNovel = !titleLow.isEmpty && !knownTitles.contains(titleLow)
        if item.isInProgress || titleIsNovel {
            return item.id
        }
    }

    // 3) Fail-closed: return nil instead of poisoning conversationIdByAgent with an unrelated historical chat!
    return nil
}

func findRenameSheetControls(_ win: AXUIElement) -> (sheet: AXUIElement, field: AXUIElement, okBtn: AXUIElement, cancelBtn: AXUIElement)? {
    guard let sheet = axChildren(win).first(where: { axString($0, kAXRoleAttribute) == "AXSheet" }) else {
        return nil
    }
    // Fail-closed guard #1: sheet MUST explicitly state it is a conversation Rename dialog.
    var hasRenameHeader = false
    var textField: AXUIElement? = nil
    var okBtn: AXUIElement? = nil
    var cancelBtn: AXUIElement? = nil

    var stack: [(AXUIElement, Int)] = [(sheet, 0)]
    var visited = 0
    while let (node, depth) = stack.popLast() {
        visited += 1
        if visited > 80 { break }
        let role = axString(node, kAXRoleAttribute)
        if role == "AXStaticText" {
            let val = axString(node, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let low = val.lowercased()
            if val.contains("重命名") || low.contains("rename") {
                hasRenameHeader = true
            }
        } else if role == "AXTextField" {
            var settable: DarwinBoolean = false
            AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable)
            if settable.boolValue {
                textField = node
            }
        } else if role == "AXButton" {
            let id = axString(node, "AXIdentifier")
            let desc = axString(node, kAXDescriptionAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let title = axString(node, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (desc.isEmpty ? title : desc).lowercased()
            if id == "action-button-2" || label == "取消" || label == "cancel" {
                cancelBtn = node
            } else if id == "action-button-1" || label == "确认" || label == "confirm" || label == "rename" || label == "save" || label == "ok" {
                okBtn = node
            }
        }
        if depth < 5 {
            for c in axChildren(node).prefix(20).reversed() {
                stack.append((c, depth + 1))
            }
        }
    }

    guard hasRenameHeader, let tf = textField, let ok = okBtn, let cancel = cancelBtn else {
        return nil
    }
    return (sheet, tf, ok, cancel)
}

func renameSidebarConversation(_ axApp: AXUIElement, convId: String, newTitle: String) -> Bool {
    let cleanTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !cleanTitle.isEmpty, let win = findMainStandardWindow(axApp) else { return false }
    // Never proceed if another sheet is already open on the window.
    if axChildren(win).contains(where: { axString($0, kAXRoleAttribute) == "AXSheet" }) {
        return false
    }
    guard let item = findSidebarConversationButton(win, id: convId) else { return false }

    // Open the sidebar item's context menu via AXShowMenu (AppKit menus return -25204 on timeout while open).
    AXUIElementSetMessagingTimeout(item, 0.35)
    let menuErr = AXUIElementPerformAction(item, kAXShowMenuAction as CFString)
    AXUIElementSetMessagingTimeout(item, 0)
    guard menuErr == .success || menuErr == .cannotComplete else { return false }

    var renameMenuItem: AXUIElement? = nil
    var openedMenu: AXUIElement? = nil
    let foundMenu = waitUntil(timeoutSec: 1.2, intervalMs: 50) {
        let curWin = findMainStandardWindow(axApp) ?? win
        let menus = findOpenFolderMenus(axApp, button: item, win: curWin)
        for m in menus {
            for mi in axChildren(m).prefix(25) {
                let t = axString(mi, kAXTitleAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if t == "重命名" || t.caseInsensitiveCompare("rename") == .orderedSame {
                    openedMenu = m
                    renameMenuItem = mi
                    return true
                }
            }
        }
        return false
    }
    guard foundMenu, let rmi = renameMenuItem else {
        if let m = openedMenu {
            _ = AXUIElementPerformAction(m, kAXCancelAction as CFString)
        } else {
            let curWin = findMainStandardWindow(axApp) ?? win
            for m in findOpenFolderMenus(axApp, button: item, win: curWin) {
                _ = AXUIElementPerformAction(m, kAXCancelAction as CFString)
            }
        }
        return false
    }

    guard AXUIElementPerformAction(rmi, kAXPressAction as CFString) == .success else {
        if let m = openedMenu { _ = AXUIElementPerformAction(m, kAXCancelAction as CFString) }
        return false
    }

    var controls: (sheet: AXUIElement, field: AXUIElement, okBtn: AXUIElement, cancelBtn: AXUIElement)? = nil
    let sheetReady = waitUntil(timeoutSec: 1.8, intervalMs: 60) {
        guard let curWin = findMainStandardWindow(axApp) else { return false }
        if let c = findRenameSheetControls(curWin) {
            controls = c
            return true
        }
        return false
    }
    guard sheetReady, let ctrl = controls else {
        return false
    }

    let setErr = AXUIElementSetAttributeValue(ctrl.field, kAXValueAttribute as CFString, cleanTitle as CFTypeRef)
    guard setErr == .success else {
        _ = AXUIElementPerformAction(ctrl.cancelBtn, kAXPressAction as CFString)
        return false
    }

    let boundReady = waitUntil(timeoutSec: 0.8, intervalMs: 50) {
        let curVal = axString(ctrl.field, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        return curVal == cleanTitle && axBool(ctrl.okBtn, kAXEnabledAttribute)
    }
    guard boundReady else {
        _ = AXUIElementPerformAction(ctrl.cancelBtn, kAXPressAction as CFString)
        return false
    }

    guard AXUIElementPerformAction(ctrl.okBtn, kAXPressAction as CFString) == .success else {
        _ = AXUIElementPerformAction(ctrl.cancelBtn, kAXPressAction as CFString)
        return false
    }

    return waitUntil(timeoutSec: 1.8, intervalMs: 70) {
        guard let curWin = findMainStandardWindow(axApp) else { return false }
        let sheetOpen = axChildren(curWin).contains { axString($0, kAXRoleAttribute) == "AXSheet" }
        if sheetOpen { return false }
        if let updated = findSidebarConversationButton(curWin, id: convId) {
            return axString(updated, kAXDescriptionAttribute).contains(cleanTitle)
        }
        return true
    }
}

func findSendButton(_ win: AXUIElement) -> AXUIElement? {
    return findElement(win, maxDepth: 9, maxVisited: 350, reverseChildren: true) {
        axString($0, kAXRoleAttribute) == "AXButton" && axString($0, "AXIdentifier") == "send_button"
    }
}

func detectConnectedFolderButtonElements(_ win: AXUIElement) -> [AXUIElement] {
    let excluded: Set<String> = [
        "附加", "移除", "共享屏幕", "Gemini", "文件夹", "选择文件夹",
        "Folder", "Folders", "Choose folder", "Attach", "Remove",
        "Share screen", "Regenerate", "More actions", "发送", "提交", "Send", "Submit"
    ]
    let buttons = collectElements(win, maxDepth: 9, maxVisited: 350, limit: 25, reverseChildren: true) { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let id = axString(el, "AXIdentifier")
        guard id.isEmpty else { return false }
        let desc = axString(el, kAXDescriptionAttribute)
        guard !desc.isEmpty && desc.count <= 40 else { return false }
        guard desc == axString(el, kAXHelpAttribute) else { return false }
        guard !excluded.contains(desc) else { return false }
        // Exclude starter suggestion chips (they expose a "关闭建议" / "Dismiss" custom AX action).
        let acts = axActions(el)
        if acts.contains(where: { $0.contains("关闭建议") || $0.lowercased().contains("dismiss") }) {
            return false
        }
        return true
    }
    var seen: Set<String> = []
    var out: [AXUIElement] = []
    for btn in buttons {
        let desc = axString(btn, kAXDescriptionAttribute)
        if !seen.contains(desc) {
            seen.insert(desc)
            out.append(btn)
        }
    }
    return out
}

func detectConnectedFolderButtons(_ win: AXUIElement) -> [String] {
    return detectConnectedFolderButtonElements(win).map { axString($0, kAXDescriptionAttribute) }
}

func waitUntil(timeoutSec: Double, intervalMs: UInt32 = 80, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeoutSec)
    while Date() < deadline {
        if condition() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(Double(intervalMs) / 1000.0))
    }
    return condition()
}

func postKeyToGemini(virtualKey: CGKeyCode, expectedPid: pid_t? = nil) -> Bool {
    guard isGeminiFrontmost(expectedPid) else { return false }
    guard let src = CGEventSource(stateID: .hidSystemState),
          let down = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: true),
          let up = CGEvent(keyboardEventSource: src, virtualKey: virtualKey, keyDown: false) else {
        return false
    }
    down.flags = []
    up.flags = []
    down.post(tap: .cghidEventTap)
    usleep(35_000)
    up.post(tap: .cghidEventTap)
    return true
}

func postReturnKeyToGemini(_ expectedPid: pid_t? = nil) -> Bool {
    return postKeyToGemini(virtualKey: 36, expectedPid: expectedPid)
}

func findFolderPickerButton(_ win: AXUIElement) -> AXUIElement? {
    let labels: Set<String> = ["文件夹", "Folder", "Folders", "选择文件夹", "Choose folder"]
    return findElement(win, maxDepth: 9, maxVisited: 300, reverseChildren: true) { el in
        guard axString(el, kAXRoleAttribute) == "AXButton" else { return false }
        let desc = axString(el, kAXDescriptionAttribute)
        let help = axString(el, kAXHelpAttribute)
        let title = axString(el, kAXTitleAttribute)
        return labels.contains(desc) || labels.contains(help) || labels.contains(title)
    }
}

func findOpenFolderMenus(_ axApp: AXUIElement, button: AXUIElement? = nil, win: AXUIElement) -> [AXUIElement] {
    var roots: [AXUIElement] = []
    if let b = button { roots.append(b) }
    roots.append(win)
    if let wins = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] {
        roots.append(contentsOf: wins)
    }
    var menus: [AXUIElement] = []
    var seen = 0
    for root in roots {
        var stack: [(AXUIElement, Int)] = [(root, 0)]
        var visited = 0
        while let (node, depth) = stack.popLast() {
            visited += 1
            seen += 1
            if visited > 350 || seen > 1200 { break }
            let role = axString(node, kAXRoleAttribute)
            if role == "AXMenu" || role == "AXPopover" || role == "AXSheet" {
                menus.append(node)
                continue
            }
            if depth >= 10 { continue }
            if depth > 0 && LEAF_SKIP_ROLES.contains(role) && role != "AXMenu" && role != "AXButton" {
                continue
            }
            if depth > 0 && role == "AXButton" { continue }
            for child in axChildren(node).suffix(30) {
                stack.append((child, depth + 1))
            }
        }
    }
    return menus
}

func dismissOpenFolderMenu(_ axApp: AXUIElement, win: AXUIElement, expectedPid: pid_t) {
    let openMenus = findOpenFolderMenus(axApp, win: win)
    if openMenus.isEmpty { return }
    for m in openMenus {
        _ = AXUIElementPerformAction(m, kAXCancelAction as CFString)
    }
    let closedViaAx = waitUntil(timeoutSec: 0.45, intervalMs: 50) {
        guard let curWin = findMainStandardWindow(axApp) else { return true }
        return findOpenFolderMenus(axApp, win: curWin).isEmpty
    }
    if !closedViaAx {
        _ = postKeyToGemini(virtualKey: 53, expectedPid: expectedPid)
        _ = waitUntil(timeoutSec: 0.6, intervalMs: 60) {
            guard let curWin = findMainStandardWindow(axApp) else { return true }
            return findOpenFolderMenus(axApp, win: curWin).isEmpty
        }
    }
    usleep(80_000)
}

func elementMatchesFolderPath(_ el: AXUIElement, normalizedPath: String) -> Bool {
    guard !normalizedPath.isEmpty else { return false }
    let role = axString(el, kAXRoleAttribute)
    guard role == "AXMenuItem" || role == "AXButton" else { return false }
    let valPath = normalizeFsPath(axString(el, kAXValueAttribute))
    if !valPath.isEmpty && valPath == normalizedPath { return true }
    for child in axChildren(el).prefix(6) {
        if axString(child, kAXRoleAttribute) == "AXStaticText" {
            let cv = normalizeFsPath(axString(child, kAXValueAttribute))
            if !cv.isEmpty && cv == normalizedPath { return true }
        }
    }
    return false
}

func elementMatchesFolderName(_ el: AXUIElement, wanted: String) -> Bool {
    let role = axString(el, kAXRoleAttribute)
    guard role == "AXMenuItem" || role == "AXButton" else { return false }
    let candidates = [
        axString(el, kAXTitleAttribute),
        axString(el, kAXDescriptionAttribute),
        axString(el, kAXHelpAttribute),
    ].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    for c in candidates {
        if c == wanted || c.caseInsensitiveCompare(wanted) == .orderedSame { return true }
    }
    // SwiftUI popovers sometimes wrap the folder name in a child AXStaticText inside an AXButton/AXMenuItem.
    for child in axChildren(el).prefix(6) {
        if axString(child, kAXRoleAttribute) == "AXStaticText" {
            let v = axString(child, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if v == wanted || v.caseInsensitiveCompare(wanted) == .orderedSame { return true }
        }
    }
    return false
}

func findFolderMenuEntry(_ axApp: AXUIElement, button: AXUIElement, win: AXUIElement, wanted: String, wantedPath: String?) -> AXUIElement? {
    let menus = findOpenFolderMenus(axApp, button: button, win: win)
    let normPath = wantedPath.map(normalizeFsPath) ?? ""
    var nameMatch: AXUIElement? = nil
    for menu in menus {
        var mStack: [(AXUIElement, Int)] = [(menu, 0)]
        var mVisited = 0
        while let (mNode, mDepth) = mStack.popLast() {
            mVisited += 1
            if mVisited > 300 { break }
            if !normPath.isEmpty && elementMatchesFolderPath(mNode, normalizedPath: normPath) {
                return mNode
            }
            if nameMatch == nil && elementMatchesFolderName(mNode, wanted: wanted) {
                nameMatch = mNode
            }
            if mDepth < 6 {
                for c in axChildren(mNode).prefix(60).reversed() {
                    mStack.append((c, mDepth + 1))
                }
            }
        }
    }
    return nameMatch
}

func findFolderMenuSearchField(_ menus: [AXUIElement]) -> AXUIElement? {
    for menu in menus {
        var stack: [(AXUIElement, Int)] = [(menu, 0)]
        var visited = 0
        while let (node, depth) = stack.popLast() {
            visited += 1
            if visited > 150 { break }
            if axString(node, kAXRoleAttribute) == "AXTextField" {
                var settable: DarwinBoolean = false
                AXUIElementIsAttributeSettable(node, kAXValueAttribute as CFString, &settable)
                if settable.boolValue { return node }
            }
            if depth < 5 {
                for c in axChildren(node).prefix(20).reversed() {
                    stack.append((c, depth + 1))
                }
            }
        }
    }
    return nil
}

func ensureConnectedFolderOnce(_ axApp: AXUIElement, win: AXUIElement, wanted: String, wantedPath: String?, expectedPid: pid_t) -> Bool {
    let existingEls = detectConnectedFolderButtonElements(win)
    let existingNames = existingEls.map { axString($0, kAXDescriptionAttribute) }
    if existingNames.contains(where: { $0 == wanted || $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
        return true
    }
    // Find either the unconnected "文件夹"/"Folder" button or an existing connected folder chip to switch folders.
    guard isGeminiFrontmost(expectedPid),
          let folderBtn = findFolderPickerButton(win) ?? existingEls.first else {
        return false
    }

    // ConnectedFolderInputChip presents an AppKit NSMenu synchronously on AXPress, causing AX IPC
    // to time out with -25204 (kAXErrorCannotComplete) even though the menu opened cleanly.
    // Use a short per-element timeout (0.35s) and proceed to inspect the opened AXMenu on .success OR .cannotComplete.
    AXUIElementSetMessagingTimeout(folderBtn, 0.35)
    let pressErr = AXUIElementPerformAction(folderBtn, kAXPressAction as CFString)
    AXUIElementSetMessagingTimeout(folderBtn, 0)
    guard pressErr == .success || pressErr == .cannotComplete else {
        dismissOpenFolderMenu(axApp, win: win, expectedPid: expectedPid)
        return false
    }

    // Wait for the folder menu popover to appear, then filter via its "搜索文件夹" AXTextField so the
    // target folder always jumps to row #1 (immune to short windows / bottom scroll fold!).
    var openMenus: [AXUIElement] = []
    let menuAppeared = waitUntil(timeoutSec: 1.2, intervalMs: 50) {
        let curWin = findMainStandardWindow(axApp) ?? win
        let ms = findOpenFolderMenus(axApp, button: folderBtn, win: curWin)
        if !ms.isEmpty {
            openMenus = ms
            return true
        }
        return false
    }
    guard menuAppeared else {
        let curWin = findMainStandardWindow(axApp) ?? win
        dismissOpenFolderMenu(axApp, win: curWin, expectedPid: expectedPid)
        return false
    }

    if let searchTf = findFolderMenuSearchField(openMenus) {
        _ = AXUIElementSetAttributeValue(searchTf, kAXValueAttribute as CFString, wanted as CFTypeRef)
        usleep(160_000)
    }

    var matchedItem: AXUIElement? = nil
    let found = waitUntil(timeoutSec: 1.5, intervalMs: 60) {
        let curWin = findMainStandardWindow(axApp) ?? win
        if let hit = findFolderMenuEntry(axApp, button: folderBtn, win: curWin, wanted: wanted, wantedPath: wantedPath) {
            matchedItem = hit
            return true
        }
        return false
    }

    guard found, let item = matchedItem else {
        // Cleanly dismiss the dropdown so focus is never trapped in the search field and no Finder sheet opens.
        let curWin = findMainStandardWindow(axApp) ?? win
        dismissOpenFolderMenu(axApp, win: curWin, expectedPid: expectedPid)
        return false
    }

    let selectErr = AXUIElementPerformAction(item, kAXPressAction as CFString)
    guard selectErr == .success || selectErr == .cannotComplete else {
        let curWin = findMainStandardWindow(axApp) ?? win
        dismissOpenFolderMenu(axApp, win: curWin, expectedPid: expectedPid)
        return false
    }

    let attached = waitUntil(timeoutSec: 1.8, intervalMs: 80) {
        guard let curWin = findMainStandardWindow(axApp) else { return false }
        let menuOpen = !findOpenFolderMenus(axApp, win: curWin).isEmpty
        if menuOpen { return false }
        return detectConnectedFolderButtons(curWin).contains {
            $0 == wanted || $0.caseInsensitiveCompare(wanted) == .orderedSame
        }
    }
    if let curWin = findMainStandardWindow(axApp), !findOpenFolderMenus(axApp, win: curWin).isEmpty {
        dismissOpenFolderMenu(axApp, win: curWin, expectedPid: expectedPid)
    }
    return attached
}

func ensureConnectedFolder(_ axApp: AXUIElement, win: AXUIElement, wantedBasename: String?, wantedPath: String?, expectedPid: pid_t) -> Bool {
    let existingNames = detectConnectedFolderButtons(win)
    guard let wanted = wantedBasename, !wanted.isEmpty else {
        return !existingNames.isEmpty
    }
    if existingNames.contains(where: { $0 == wanted || $0.caseInsensitiveCompare(wanted) == .orderedSame }) {
        return true
    }
    if ensureConnectedFolderOnce(axApp, win: win, wanted: wanted, wantedPath: wantedPath, expectedPid: expectedPid) {
        return true
    }
    // Single clean retry after brief settle (handles transient SwiftUI composer re-mount right after Task Mode switch).
    usleep(350_000)
    guard let retryWin = findMainStandardWindow(axApp) else { return false }
    return ensureConnectedFolderOnce(axApp, win: retryWin, wanted: wanted, wantedPath: wantedPath, expectedPid: expectedPid)
}

func runProbe() -> Never {
    let allInstances = listGeminiInstancesInfo()
    if isProcessSandboxed() {
        emitJSON(ProbeResponse(
            ok: false,
            code: "SANDBOX_BLOCKED",
            accessibilityTrusted: false,
            geminiRunning: !allInstances.isEmpty,
            geminiPid: findGeminiApp()?.processIdentifier,
            geminiAppName: findGeminiApp()?.bundleURL?.lastPathComponent,
            geminiInstances: allInstances,
            mainWindowTitle: nil,
            newChatMenuFound: false,
            pasteMenuFound: false,
            taskModeButtonFound: false,
            taskModeSelected: false,
            textAreaFound: false,
            textAreaEmpty: false,
            connectedFolders: []
        ))
    }
    let trusted = AXIsProcessTrusted()
    guard let app = findGeminiApp() else {
        emitJSON(ProbeResponse(
            ok: false,
            code: "GEMINI_NOT_RUNNING",
            accessibilityTrusted: trusted,
            geminiRunning: false,
            geminiPid: nil,
            mainWindowTitle: nil,
            newChatMenuFound: false,
            pasteMenuFound: false,
            taskModeButtonFound: false,
            taskModeSelected: false,
            textAreaFound: false,
            textAreaEmpty: false,
            connectedFolders: []
        ))
    }
    guard trusted else {
        emitJSON(ProbeResponse(
            ok: false,
            code: "ACCESSIBILITY_NOT_GRANTED",
            accessibilityTrusted: false,
            geminiRunning: true,
            geminiPid: app.processIdentifier,
            mainWindowTitle: nil,
            newChatMenuFound: false,
            pasteMenuFound: false,
            taskModeButtonFound: false,
            taskModeSelected: false,
            textAreaFound: false,
            textAreaEmpty: false,
            connectedFolders: []
        ))
    }
    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(axApp, 2.0)

    // Probe a basic attribute to catch macOS Seatbelt sandbox IPC denial.
    var testVal: AnyObject?
    let probeErr = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &testVal)
    if probeErr == .apiDisabled {
        emitJSON(ProbeResponse(
            ok: false,
            code: "ACCESSIBILITY_NOT_GRANTED",
            accessibilityTrusted: false,
            geminiRunning: true,
            geminiPid: app.processIdentifier,
            mainWindowTitle: nil,
            newChatMenuFound: false,
            pasteMenuFound: false,
            taskModeButtonFound: false,
            taskModeSelected: false,
            textAreaFound: false,
            textAreaEmpty: false,
            connectedFolders: []
        ))
    }
    if probeErr != .success {
        emitJSON(ProbeResponse(
            ok: false,
            code: "SANDBOX_OR_IPC_BLOCKED",
            accessibilityTrusted: trusted,
            geminiRunning: true,
            geminiPid: app.processIdentifier,
            mainWindowTitle: nil,
            newChatMenuFound: false,
            pasteMenuFound: false,
            taskModeButtonFound: false,
            taskModeSelected: false,
            textAreaFound: false,
            textAreaEmpty: false,
            connectedFolders: []
        ))
    }

    let mainWin = findMainStandardWindow(axApp)
    let newChatMenu = findMenuItem(axApp, cmdChar: "O", cmdModifiers: 1)
    let pasteMenu = findMenuItem(axApp, cmdChar: "V", cmdModifiers: 0)
    let taskBtn = mainWin.flatMap { findTaskModeButton($0) }
    let textArea = mainWin.flatMap { findTextArea($0) }
    let textEmpty = textArea.map { axString($0, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
    let folders = mainWin.map { detectConnectedFolderButtons($0) } ?? []

    emitJSON(ProbeResponse(
        ok: mainWin != nil && (newChatMenu != nil || (mainWin.flatMap { findNewChatButton($0) } != nil)) && pasteMenu != nil,
        code: mainWin != nil ? "OK" : "NO_MAIN_WINDOW",
        accessibilityTrusted: true,
        geminiRunning: true,
        geminiPid: app.processIdentifier,
        geminiAppName: app.bundleURL?.lastPathComponent,
        geminiInstances: allInstances,
        mainWindowTitle: mainWin.map { axString($0, kAXTitleAttribute) },
        newChatMenuFound: newChatMenu != nil,
        pasteMenuFound: pasteMenu != nil,
        taskModeButtonFound: taskBtn != nil,
        taskModeSelected: taskBtn.map { axBool($0, kAXSelectedAttribute) } ?? false,
        textAreaFound: textArea != nil,
        textAreaEmpty: textEmpty,
        connectedFolders: folders
    ))
}

func performLaunch() -> (LaunchResponse, Int32) {
    let stdinData = FileHandle.standardInput.readDataToEndOfFile()
    guard let req = try? JSONDecoder().decode(LaunchRequest.self, from: stdinData) else {
        return (LaunchResponse(
            ok: false,
            code: "INVALID_REQUEST",
            message: "Invalid JSON launch payload on stdin.",
            accessibilityTrusted: AXIsProcessTrusted(),
            geminiRunning: findGeminiApp() != nil,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    if req.workers.isEmpty || req.workers.count > HARD_MAX_WORKERS {
        return (LaunchResponse(
            ok: false,
            code: "INVALID_WORKER_COUNT",
            message: "Scenario A launcher requires 1..\(HARD_MAX_WORKERS) workers per call (got \(req.workers.count)).",
            accessibilityTrusted: AXIsProcessTrusted(),
            geminiRunning: findGeminiApp() != nil,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    for w in req.workers {
        if w.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
           w.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return (LaunchResponse(
                ok: false,
                code: "INVALID_WORKER_SPEC",
                message: "Each worker must include a non-empty name and prompt.",
                accessibilityTrusted: AXIsProcessTrusted(),
                geminiRunning: findGeminiApp() != nil,
                returnedToPreviousChat: false,
                results: []
            ), 1)
        }
    }

    let autoSend = req.autoSend ?? true
    let autoRename = req.autoRename ?? true
    let requireTaskMode = req.requireTaskMode ?? true
    let requireFolder = req.requireFolder ?? !(req.projectBasename ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    let returnToPrev = req.returnToPreviousChat ?? true
    let dryRun = req.dryRun ?? false

    if dryRun {
        let outcomes = req.workers.map {
            WorkerOutcome(
                name: $0.name,
                status: "dry_run",
                taskModeConfirmed: requireTaskMode,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Dry run only; no UI actions executed."
            )
        }
        return (LaunchResponse(
            ok: true,
            code: "DRY_RUN_OK",
            message: "Validated \(req.workers.count) worker(s) in dry-run mode.",
            accessibilityTrusted: AXIsProcessTrusted(),
            geminiRunning: findGeminiApp() != nil,
            returnedToPreviousChat: false,
            results: outcomes
        ), 0)
    }

    if isProcessSandboxed() {
        return (LaunchResponse(
            ok: false,
            code: "SANDBOX_BLOCKED",
            message: "Process is running inside a macOS Seatbelt sandbox, which denies Accessibility/WindowServer/Pasteboard IPC. Run swarm-launch directly from your macOS Terminal instead.",
            accessibilityTrusted: false,
            geminiRunning: findGeminiApp() != nil,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    let trusted = AXIsProcessTrusted()
    let hasExplicitTarget = (req.effectiveTargetPid != nil || req.effectiveTargetBundleId != nil || req.effectiveTargetAppPath != nil)
    let anyGeminiRunning = !findAllGeminiApps().isEmpty
    guard let app = findGeminiApp(
        targetPid: req.effectiveTargetPid,
        targetBundleId: req.effectiveTargetBundleId,
        targetAppPath: req.effectiveTargetAppPath
    ) else {
        let code = (hasExplicitTarget && anyGeminiRunning) ? "TARGET_GEMINI_NOT_RUNNING" : "GEMINI_NOT_RUNNING"
        let message = (hasExplicitTarget && anyGeminiRunning)
            ? "Specified target Gemini instance (pid=\(req.effectiveTargetPid.map(String.init) ?? "auto")) is not running."
            : "Gemini.app (com.google.GeminiMacOS) is not running."
        return (LaunchResponse(
            ok: false,
            code: code,
            message: message,
            accessibilityTrusted: trusted,
            geminiRunning: anyGeminiRunning,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    guard trusted else {
        return (LaunchResponse(
            ok: false,
            code: "ACCESSIBILITY_NOT_GRANTED",
            message: "macOS Accessibility permission is not granted for this process. Grant it in System Settings -> Privacy & Security -> Accessibility.",
            accessibilityTrusted: false,
            geminiRunning: true,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    let axApp = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(axApp, 2.5)

    // Probe AX access before touching anything (detects Seatbelt sandbox block; retry once on transient .cannotComplete when Gemini is briefly busy).
    var probeWins: AnyObject?
    var probeErr = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &probeWins)
    if probeErr == .cannotComplete {
        usleep(450_000)
        probeErr = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &probeWins)
    }
    if probeErr != .success {
        let code = (probeErr == .apiDisabled) ? "ACCESSIBILITY_NOT_GRANTED" : "SANDBOX_OR_IPC_BLOCKED"
        return (LaunchResponse(
            ok: false,
            code: code,
            message: "Cannot access Gemini.app Accessibility API (AXError=\(probeErr.rawValue)). Ensure Accessibility is enabled AND 'Allow full file access' is enabled for Swarm Board in Gemini Connected Apps.",
            accessibilityTrusted: probeErr != .apiDisabled,
            geminiRunning: true,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

func isAnyMicrophoneInputRunningForLaunch() -> Bool {
    var devicesAddr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, 0, nil, &size) == noErr,
          size > 0 else {
        return false
    }
    let count = Int(size) / MemoryLayout<AudioDeviceID>.size
    var devices = [AudioDeviceID](repeating: 0, count: count)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devicesAddr, 0, nil, &size, &devices) == noErr else {
        return false
    }
    for dev in devices {
        var inStreamAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var inSize: UInt32 = 0
        if AudioObjectGetPropertyDataSize(dev, &inStreamAddr, 0, nil, &inSize) != noErr || inSize == 0 { continue }
        var runAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var running: UInt32 = 0
        var runSize = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectGetPropertyData(dev, &runAddr, 0, nil, &runSize, &running) == noErr && running != 0 {
            return true
        }
    }
    return false
}

func isKeyboardActiveForLaunch(graceSeconds: TimeInterval = 5.0) -> Bool {
    if isAnyMicrophoneInputRunningForLaunch() {
        return true
    }
    let modifierMask: CGEventFlags = [
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskSecondaryFn
    ]
    let flags = CGEventSource.flagsState(.hidSystemState)
    if !flags.intersection(modifierMask).isEmpty {
        return true
    }
    let kbEvents: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
    for ev in kbEvents {
        let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
        if s >= 0 && s < graceSeconds {
            return true
        }
    }
    // Scan full 0..<128 raw HID keyState (including Fn=63, CapsLock=57, modifiers) when caller daemon supplies calibrated SWARM_STUCK_KEYCODES
    if let stuckRaw = ProcessInfo.processInfo.environment["SWARM_STUCK_KEYCODES"] {
        let stuck = Set(stuckRaw.split(separator: ",").compactMap { UInt16($0.trimmingCharacters(in: .whitespaces)) }.map { CGKeyCode($0) })
        for raw in 0..<128 {
            let code = CGKeyCode(raw)
            if stuck.contains(code) { continue }
            if CGEventSource.keyState(.hidSystemState, key: code) {
                return true
            }
        }
    }
    return false
}

// Acquire cross-process UI lockfile so GeminiAXBridge pauses background sidebar switches / RETURN while launching.
    let launcherLockPath = "/tmp/swarm-window-launcher.lock"
    func touchLauncherLock() {
        let payload = "{\"pid\":\(ProcessInfo.processInfo.processIdentifier),\"at\":\(Int(Date().timeIntervalSince1970))}"
        try? payload.write(toFile: launcherLockPath, atomically: true, encoding: .utf8)
    }
    touchLauncherLock()
    defer {
        try? FileManager.default.removeItem(atPath: launcherLockPath)
    }

    // Remember the user's previous frontmost app so we restore focus back cleanly right after launching.
    let previousFrontApp = NSWorkspace.shared.frontmostApplication
    defer {
        if let prev = previousFrontApp,
           prev.processIdentifier != app.processIdentifier,
           !prev.isTerminated,
           isGeminiFrontmost(app.processIdentifier) {
            usleep(120_000)
            _ = prev.activate(options: [])
        }
    }

    let ignoreKeyboardGuard = (req.ignoreKeyboardGuard ?? false)
        || (ProcessInfo.processInfo.environment["SWARM_IGNORE_KEYBOARD_GUARD"] == "1")
    if !ignoreKeyboardGuard && isKeyboardActiveForLaunch(graceSeconds: 5.0) {
        return (LaunchResponse(
            ok: false,
            code: "USER_KEYBOARD_ACTIVE",
            message: "Keyboard activity detected (key held down or input within 5s); deferred window activation to avoid interrupting typing or push-to-talk.",
            accessibilityTrusted: true,
            geminiRunning: true,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    // Bring Gemini.app to front reliably across macOS Cooperative Activation and verify live via AXFocusedApplication.
    activateGemini(app, axApp: axApp)
    let becameFront = waitUntil(timeoutSec: 3.0, intervalMs: 60) { isGeminiFrontmost(app.processIdentifier) }
    guard becameFront else {
        return (LaunchResponse(
            ok: false,
            code: "FRONTMOST_CHECK_FAILED",
            message: "Could not focus Gemini.app cleanly; aborted to prevent pasting into another application.",
            accessibilityTrusted: true,
            geminiRunning: true,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    guard let initialWin = findMainStandardWindow(axApp) else {
        return (LaunchResponse(
            ok: false,
            code: "NO_MAIN_WINDOW",
            message: "Gemini.app has no accessible main chat window.",
            accessibilityTrusted: true,
            geminiRunning: true,
            returnedToPreviousChat: false,
            results: []
        ), 1)
    }

    let initialSidebarInfos = collectSidebarButtonInfos(initialWin, limit: 80)
    let previousSidebarId = returnToPrev ? initialSidebarInfos.first(where: { $0.isSelected })?.id : nil
    var knownSidebarIds = Set(initialSidebarInfos.map { $0.id })
    var knownSidebarTitles = Set(initialSidebarInfos.map { $0.cleanTitle.lowercased() }.filter { !$0.isEmpty })

    // Preserve the user's existing clipboard string and always restore when performLaunch() returns.
    let pasteboard = NSPasteboard.general
    let originalClipboard = pasteboard.string(forType: .string)
    var clipboardModified = false
    defer {
        if clipboardModified {
            pasteboard.clearContents()
            if let orig = originalClipboard {
                pasteboard.setString(orig, forType: .string)
            }
        }
    }

    struct PendingRename {
        let outcomeIndex: Int
        let convId: String
        let title: String
        let submittedAt: Date
    }

    var outcomes: [WorkerOutcome] = []
    var pendingRenames: [PendingRename] = []

    for (idx, worker) in req.workers.enumerated() {
        guard isGeminiFrontmost(app.processIdentifier) else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: false,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Aborted: Gemini.app lost frontmost focus before launching \(worker.name)."
            ))
            return (LaunchResponse(
                ok: false,
                code: "FRONTMOST_LOST",
                message: "Aborted mid-batch because another application became frontmost.",
                accessibilityTrusted: true,
                geminiRunning: true,
                returnedToPreviousChat: false,
                results: outcomes
            ), 1)
        }

        // 1) Open a fresh chat inside Gemini.app via native AX menu item (Shift+Cmd+O) or New Chat button.
        touchLauncherLock()
        let newChatMenu = findMenuItem(axApp, cmdChar: "O", cmdModifiers: 1)
        var opened = false
        if let mi = newChatMenu {
            opened = (AXUIElementPerformAction(mi, kAXPressAction as CFString) == .success)
        }
        if !opened, let win = findMainStandardWindow(axApp), let btn = findNewChatButton(win) {
            opened = (AXUIElementPerformAction(btn, kAXPressAction as CFString) == .success)
        }
        if !opened {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "failed",
                taskModeConfirmed: false,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Could not trigger Gemini New Chat menu/button (Shift+Cmd+O)."
            ))
            continue
        }

        // 2) Wait until the fresh conversation has an empty AXTextArea AND mode toggle (proves we actually
        //    transitioned to a brand-new blank chat, never the previous worker's empty follow-up box!).
        var activeWin: AXUIElement?
        var textArea: AXUIElement?
        let ready = waitUntil(timeoutSec: 4.0, intervalMs: 90) {
            guard let w = findMainStandardWindow(axApp), let ta = findTextArea(w) else { return false }
            let val = axString(ta, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            guard val.isEmpty else { return false }
            if requireTaskMode && findTaskModeButton(w) == nil {
                return false
            }
            activeWin = w
            textArea = ta
            return true
        }
        guard ready, let win = activeWin, textArea != nil else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: false,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Aborted: new chat did not reach an empty Task-Mode-capable draft within 4.0s."
            ))
            continue
        }

        // 3) Ensure Task Mode (chat-input-mode-assign) is selected so local tools & folders are active.
        var taskModeConfirmed = false
        var toggledTaskMode = false
        if let assignBtn = findTaskModeButton(win) {
            if axBool(assignBtn, kAXSelectedAttribute) {
                taskModeConfirmed = true
            } else {
                toggledTaskMode = true
                _ = AXUIElementPerformAction(assignBtn, kAXPressAction as CFString)
                taskModeConfirmed = waitUntil(timeoutSec: 2.2, intervalMs: 80) {
                    guard let w = findMainStandardWindow(axApp), let b = findTaskModeButton(w) else { return false }
                    return axBool(b, kAXSelectedAttribute)
                }
            }
        }
        if requireTaskMode && !taskModeConfirmed {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: false,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Aborted: could not verify Task Mode (chat-input-mode-assign) on the new chat."
            ))
            continue
        }
        if toggledTaskMode {
            // Brief settle so ConnectedFolderInputChip finishes mounting after Task Mode transition.
            usleep(180_000)
        }

        // Re-fetch active window after Task Mode toggle and auto-attach matching recent project folder if missing.
        guard let modeWin = findMainStandardWindow(axApp) else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Aborted: main window unavailable after switching to Task Mode."
            ))
            continue
        }
        let folderOk = ensureConnectedFolder(
            axApp,
            win: modeWin,
            wantedBasename: req.projectBasename,
            wantedPath: req.projectPath,
            expectedPid: app.processIdentifier
        )

        guard let freshWin = findMainStandardWindow(axApp) else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: folderOk,
                pasted: false,
                submitted: false,
                note: "Aborted: main window unavailable after Task Mode / folder selection."
            ))
            continue
        }
        // Guarantee no folder popover/menu remains open before proceeding or aborting.
        if !findOpenFolderMenus(axApp, win: freshWin).isEmpty {
            dismissOpenFolderMenu(axApp, win: freshWin, expectedPid: app.processIdentifier)
        }
        // Fail-closed: NEVER paste or send a worker prompt without its project folder attached!
        if requireFolder && !folderOk {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: false,
                pasted: false,
                submitted: false,
                note: "Aborted: could not attach project folder '\(req.projectBasename ?? "")'; refused to send without folder access."
            ))
            continue
        }
        guard let readyWin = findMainStandardWindow(axApp), let freshTa = findTextArea(readyWin) else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: folderOk,
                pasted: false,
                submitted: false,
                note: "Aborted: text area unavailable after Task Mode / folder selection."
            ))
            continue
        }

        // 4) Focus AXTextArea, confirm it is still empty, and paste via Gemini.app's own Edit -> Paste menu item.
        guard isGeminiFrontmost(app.processIdentifier) else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: folderOk,
                pasted: false,
                submitted: false,
                note: "Aborted: Gemini.app lost focus before pasting."
            ))
            break
        }

        _ = AXUIElementSetAttributeValue(freshTa, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        usleep(80_000)

        let stillEmpty = axString(freshTa, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        guard stillEmpty else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "aborted",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: folderOk,
                pasted: false,
                submitted: false,
                note: "Aborted: text area was no longer empty before paste."
            ))
            continue
        }

        pasteboard.clearContents()
        pasteboard.setString(worker.prompt, forType: .string)
        clipboardModified = true
        usleep(60_000)

        var pasteErr: AXError = .failure
        var pasted = false
        for attempt in 0..<2 {
            guard isGeminiFrontmost(app.processIdentifier), let pasteMenu = findMenuItem(axApp, cmdChar: "V", cmdModifiers: 0) else {
                break
            }
            if attempt > 0 {
                if let w = findMainStandardWindow(axApp), let ta = findTextArea(w) {
                    _ = AXUIElementSetAttributeValue(ta, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                    usleep(100_000)
                }
            }
            pasteErr = AXUIElementPerformAction(pasteMenu, kAXPressAction as CFString)
            if pasteErr == .success {
                pasted = waitUntil(timeoutSec: 1.5, intervalMs: 70) {
                    guard let w = findMainStandardWindow(axApp), let curTa = findTextArea(w) else { return false }
                    return !axString(curTa, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                }
                if pasted { break }
            }
        }
        guard pasted else {
            outcomes.append(WorkerOutcome(
                name: worker.name,
                status: "failed",
                taskModeConfirmed: taskModeConfirmed,
                connectedFolderDetected: folderOk,
                pasted: false,
                submitted: false,
                note: "Paste into Gemini AXTextArea did not take effect (AXError=\(pasteErr.rawValue))."
            ))
            continue
        }

        // 5) Optional single submit (prefer native AX send_button, which is immune to Chinese IME; fallback to single Return).
        var submitted = false
        var submittedAt: Date? = nil
        var capturedConvId: String? = nil
        var note: String? = nil
        if autoSend {
            if let w = findMainStandardWindow(axApp) {
                let curInfos = collectSidebarButtonInfos(w, limit: 80)
                knownSidebarIds.formUnion(curInfos.map { $0.id })
                knownSidebarTitles.formUnion(curInfos.map { $0.cleanTitle.lowercased() }.filter { !$0.isEmpty })
            }
            usleep(120_000)
            if isGeminiFrontmost(app.processIdentifier) {
                var triggered = false
                if let w = findMainStandardWindow(axApp), let sendBtn = findSendButton(w), axBool(sendBtn, kAXEnabledAttribute) {
                    let sErr = AXUIElementPerformAction(sendBtn, kAXPressAction as CFString)
                    triggered = (sErr == .success)
                }
                if !triggered {
                    if let w = findMainStandardWindow(axApp), let curTa = findTextArea(w) {
                        _ = AXUIElementSetAttributeValue(curTa, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                        usleep(50_000)
                    }
                    triggered = postReturnKeyToGemini(app.processIdentifier)
                }
                if triggered {
                    submitted = waitUntil(timeoutSec: 2.5, intervalMs: 100) {
                        guard let w = findMainStandardWindow(axApp), let curTa = findTextArea(w) else { return true }
                        return axString(curTa, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    }
                    if submitted {
                        submittedAt = Date()
                        // Always capture the brand-new sidebar conversation ID right after submit (~0.6-1.5s)
                        // so AI Supervisor tracks it by immutable ID without ever needing right-click autoRename!
                        var foundNewId: String? = nil
                        _ = waitUntil(timeoutSec: 2.2, intervalMs: 80) {
                            if let cid = findNewSidebarConversationId(
                                axApp,
                                excluding: knownSidebarIds,
                                knownTitles: knownSidebarTitles,
                                workerName: worker.name
                            ) {
                                foundNewId = cid
                                return true
                            }
                            return false
                        }
                        if let cid = foundNewId {
                            knownSidebarIds.insert(cid)
                            capturedConvId = cid
                        }
                    } else {
                        note = "Prompt pasted into Gemini Task Mode, but input did not clear after submit; user may press Return manually."
                    }
                } else {
                    note = "Prompt pasted, but submit was skipped because Gemini lost focus."
                }
            } else {
                note = "Prompt pasted, but Gemini lost focus before submitting."
            }
        } else {
            note = "Prompt pasted into Gemini Task Mode (auto_send=false); press Return to start."
        }

        let outcomeIndex = outcomes.count
        outcomes.append(WorkerOutcome(
            name: worker.name,
            status: (autoSend ? (submitted ? "launched" : "pasted_needs_send") : "pasted"),
            taskModeConfirmed: taskModeConfirmed,
            connectedFolderDetected: folderOk,
            pasted: true,
            submitted: submitted,
            renamed: false,
            conversationId: capturedConvId,
            note: note
        ))
        if autoRename, submitted, let cid = capturedConvId, let ts = submittedAt {
            pendingRenames.append(PendingRename(
                outcomeIndex: outcomeIndex,
                convId: cid,
                title: worker.name,
                submittedAt: ts
            ))
        }

        if idx + 1 < req.workers.count {
            // Polite wave pacing: ensure at least 750ms elapsed since submit (+ extra 1200ms every 2 workers).
            let minGapSec = ((idx + 1) % 2 == 0) ? 1.95 : 0.75
            let elapsed = submittedAt.map { Date().timeIntervalSince($0) } ?? 0
            let remaining = minGapSec - elapsed
            if remaining > 0.05 {
                usleep(useconds_t(remaining * 1_000_000))
            }
        }
    }

    // 6) Post-batch auto-rename: wait until Gemini's ~3.1s auto-title settles per conversation, then rename via native Rename sheet.
    if autoRename && !pendingRenames.isEmpty {
        for job in pendingRenames {
            let elapsed = Date().timeIntervalSince(job.submittedAt)
            let waitNeeded = 4.2 - elapsed
            if waitNeeded > 0.05 {
                RunLoop.current.run(until: Date().addingTimeInterval(waitNeeded))
            }
            let ok = renameSidebarConversation(axApp, convId: job.convId, newTitle: job.title)
            outcomes[job.outcomeIndex].renamed = ok
            usleep(120_000)
        }
    }

    // Best-effort: return UI selection to the Manager's previous sidebar conversation.
    var returned = false
    if let prevId = previousSidebarId, isGeminiFrontmost(app.processIdentifier), let win = findMainStandardWindow(axApp) {
        usleep(250_000)
        if let prevBtn = findSidebarConversationButton(win, id: prevId) {
            returned = (AXUIElementPerformAction(prevBtn, kAXPressAction as CFString) == .success)
        }
    }

    let allOk = !outcomes.isEmpty && outcomes.allSatisfy { $0.status == "launched" || $0.status == "pasted" }
    let anyPasted = outcomes.contains { $0.pasted }
    return (LaunchResponse(
        ok: allOk,
        code: allOk ? "OK" : (anyPasted ? "PARTIAL" : "FAILED"),
        message: allOk
            ? "Launched \(outcomes.count) local Gemini worker chat(s) in Task Mode."
            : "Completed with partial/failed worker launches; see results.",
        accessibilityTrusted: true,
        geminiRunning: true,
        geminiPid: app.processIdentifier,
        geminiAppName: app.bundleURL?.lastPathComponent,
        returnedToPreviousChat: returned,
        results: outcomes
    ), allOk ? 0 : 1)
}

func runLaunch() -> Never {
    let (resp, code) = performLaunch()
    emitJSON(resp, exitCode: code)
}

let args = Array(CommandLine.arguments.dropFirst())
if args.contains("--probe") {
    runProbe()
} else if args.contains("--launch") {
    runLaunch()
} else {
    fputs("Usage: swarm-window-launcher [--probe | --launch]\n", stderr)
    exit(2)
}
