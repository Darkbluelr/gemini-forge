import Foundation
import AppKit
import ApplicationServices
import CoreAudio

// ============================================================================
// MARK: - 键盘/语音/输入防打扰护栏状态（Swift extension 禁止存储静态属性，集中存放于此）
// ============================================================================

enum InputGuardState {
    fileprivate static let stuckKeysLock = NSLock()
    fileprivate static var baselineStuckKeys: Set<CGKeyCode> = []
    fileprivate static var baselineStuckFlags: CGEventFlags = []
    fileprivate static var stuckKeyHoldTracker: [CGKeyCode: Date] = [:]
    fileprivate static var stuckFlagHoldTracker: [UInt64: Date] = [:]
    fileprivate static var baselineInitialized = false
    fileprivate static let voiceLock = NSLock()
    fileprivate static var micActiveSince: Date? = nil
    fileprivate static var lastVoiceActiveAt: Date? = nil
    fileprivate static let keyboardEventTypes: [CGEventType] = [.keyDown, .keyUp, .flagsChanged]
    fileprivate static let mouseClickEventTypes: [CGEventType] = [
        .leftMouseDown,
        .leftMouseUp,
        .leftMouseDragged,
        .rightMouseDown,
        .rightMouseUp,
        .rightMouseDragged,
        .otherMouseDown
    ]
    fileprivate static let pointerMotionEventTypes: [CGEventType] = [
        .mouseMoved,
        .scrollWheel
    ]
    // 仅检测主动按住的修饰键（排除 CapsLock 与小键盘锁定标志）
    fileprivate static let activeModifierMask: CGEventFlags = [
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskSecondaryFn
    ]
    fileprivate static let trackedModifierFlags: [CGEventFlags] = [
        .maskShift,
        .maskControl,
        .maskAlternate,
        .maskCommand,
        .maskSecondaryFn
    ]
    // 全量 0..<128 物理键码（含 Fn=63、CapsLock=57、左右 Option/Command/Shift/Control），
    // 通过 HID 硬件态 + baselineStuckKeys 自校准检测：即使语音输入法（如豆包输入法）用 CGEventTap 吞掉了按键事件，仍可 100% 检出物理按住。
    fileprivate static let allScannableKeyCodes: [CGKeyCode] = (0..<128).map { CGKeyCode($0) }
}

extension AXHelper {
    struct InputGuardSnapshot {
        let idleSeconds: TimeInterval
        let keyboardActive: Bool
        let voiceActive: Bool
        let hasUnsentDraft: Bool
        let cursorOverVisibleWindow: Bool
        let userInteracting: Bool
        let reason: String
    }

    private static func minSecondsSinceEvents(_ eventTypes: [CGEventType]) -> TimeInterval {
        var minIdle: TimeInterval = .greatestFiniteMagnitude
        for ev in eventTypes {
            let s = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: ev)
            if s >= 0 && s < minIdle {
                minIdle = s
            }
        }
        return minIdle == .greatestFiniteMagnitude ? 9999.0 : minIdle
    }

    /// 获取距离最近一次全局键盘事件（按键按下、抬起、修饰键变化）的秒数
    static func secondsSinceLastKeyboardInput() -> TimeInterval {
        return minSecondsSinceEvents(InputGuardState.keyboardEventTypes)
    }

    private static func secondsSinceLastMouseClick() -> TimeInterval {
        return minSecondsSinceEvents(InputGuardState.mouseClickEventTypes)
    }

    private static func secondsSinceLastPointerMotion() -> TimeInterval {
        return minSecondsSinceEvents(InputGuardState.pointerMotionEventTypes)
    }

    /// 检测本机任意音频输入设备（麦克风）当前是否正在录音（仅查询 Input 作用域，避免蓝牙耳机/扬声器播放声音误触 3 分钟假锁死）
    static func isAnyMicrophoneInputRunning() -> Bool {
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
            if AudioObjectGetPropertyDataSize(dev, &inStreamAddr, 0, nil, &inSize) != noErr || inSize == 0 {
                continue
            }
            var runAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
                mScope: kAudioObjectPropertyScopeInput,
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

    /// 检测屏幕上是否存在语音输入法/听写悬浮窗（排除菜单栏常驻图标、透明辅助窗与常规设置/主窗口）
    private static func hasVisibleVoiceInputOverlay(windowList: [[String: Any]]? = nil) -> Bool {
        let list = windowList ?? (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
        guard let list = list else { return false }
        for w in list {
            let owner = ((w[kCGWindowOwnerName as String] as? String) ?? "").lowercased()
            guard owner.contains("doubaoime") || owner.contains("dictation") ||
                  owner.contains("superwhisper") || owner.contains("typeless") || owner.contains("wispr") else {
                continue
            }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            guard alpha > 0.01 else { continue }

            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            guard let bounds = w[kCGWindowBounds as String] as? [String: Any],
                  let bw = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let bh = (bounds["Height"] as? NSNumber)?.doubleValue,
                  bw >= 20, bh >= 16 else {
                continue
            }
            let by = (bounds["Y"] as? NSNumber)?.doubleValue ?? 0.0

            // 排除常驻菜单栏状态图标（kCGStatusWindowLevel=25 且贴近屏幕顶部、高度 <= 40）
            if layer == 25 && by < 44 && bh <= 40 {
                continue
            }

            let winName = ((w[kCGWindowName as String] as? String) ?? "").lowercased()
            if winName.contains("settings") || winName.contains("preferences") ||
               winName.contains("设置") || winName.contains("偏好") {
                continue
            }

            // 仅匹配悬浮层（layer > 0 且排除超大常驻主窗）或紧凑型语音 HUD（layer == 0 且 height <= 260 && width <= 700）
            let isFloatingOverlay = (layer > 0 && !(bh > 420 && bw > 600))
            let isCompactHUD = (layer == 0 && bh <= 260 && bw <= 700)
            if isFloatingOverlay || isCompactHUD {
                return true
            }
        }
        return false
    }

    private static func evaluateVoiceInputActive(
        micRunning: Bool,
        overlayVisible: Bool,
        graceSeconds: TimeInterval,
        now: Date
    ) -> Bool {
        InputGuardState.voiceLock.lock()
        defer { InputGuardState.voiceLock.unlock() }
        if micRunning {
            if InputGuardState.micActiveSince == nil {
                InputGuardState.micActiveSince = now
            }
            let duration = now.timeIntervalSince(InputGuardState.micActiveSince!)
            if duration <= 180.0 || overlayVisible {
                InputGuardState.lastVoiceActiveAt = now
                return true
            }
            // 超过 3 分钟连续占用麦克风且无语音输入法浮窗，大概率是语音/视频会议而非单次语音输入，不永久锁死后台审批
            return false
        }
        InputGuardState.micActiveSince = nil
        if overlayVisible {
            InputGuardState.lastVoiceActiveAt = now
            return true
        }
        if let last = InputGuardState.lastVoiceActiveAt, now.timeIntervalSince(last) < max(0.0, graceSeconds) {
            return true
        }
        return false
    }

    /// 语音输入防打扰护栏：麦克风正在录音（单段 <= 3 分钟，或可见语音输入悬浮窗）及结束说话后 graceSeconds 秒内（等待语音转文字上屏）均返回 true
    static func isVoiceInputActive(graceSeconds: TimeInterval = 5.0) -> Bool {
        let now = Date()
        let micRunning = isAnyMicrophoneInputRunning()
        let overlayVisible = hasVisibleVoiceInputOverlay(windowList: nil)
        return evaluateVoiceInputActive(
            micRunning: micRunning,
            overlayVisible: overlayVisible,
            graceSeconds: graceSeconds,
            now: now
        )
    }

    private static func probeRawPressedKeys() -> Set<CGKeyCode> {
        var pressed = Set<CGKeyCode>()
        for code in InputGuardState.allScannableKeyCodes {
            if CGEventSource.keyState(.hidSystemState, key: code) {
                pressed.insert(code)
            }
        }
        return pressed
    }

    /// 自校准硬件幽灵粘滞键与粘滞修饰键（如长期常置 true 的小键盘键码或修饰位）：
    /// - 仅在启动首帧（t=0）或同一键码/修饰位无间断持续按住 >= 30 秒且 kbIdle >= 30s 且未录音时才纳入基线；
    /// - 严禁在刚按下语音热键后的 100-300ms（CoreAudio 尚未报告 micRunning 前）将其吞进基线！
    /// - 一旦某键或修饰位恢复释放，立刻移出基线。
    private static func inspectActiveKeysAndFlags(
        kbIdle: TimeInterval,
        micRunning: Bool,
        now: Date
    ) -> (activeKeys: Set<CGKeyCode>, activeFlags: CGEventFlags, stuckBaseline: Set<CGKeyCode>) {
        let rawPressed = probeRawPressedKeys()
        let currentActiveFlags = CGEventSource.flagsState(.hidSystemState).intersection(InputGuardState.activeModifierMask)

        InputGuardState.stuckKeysLock.lock()
        defer { InputGuardState.stuckKeysLock.unlock() }

        // 一旦某键或修饰位抬起（不再为 true），立刻移出幽灵粘滞基线
        InputGuardState.baselineStuckKeys = InputGuardState.baselineStuckKeys.intersection(rawPressed)
        InputGuardState.baselineStuckFlags = InputGuardState.baselineStuckFlags.intersection(currentActiveFlags)

        if !InputGuardState.baselineInitialized {
            // 启动首帧记录硬件初始粘滞键与粘滞修饰位；若启动瞬间恰好有真实按键被按住，抬起后上一行 intersection 会立刻将其移出基线
            InputGuardState.baselineStuckKeys.formUnion(rawPressed)
            InputGuardState.baselineStuckFlags.formUnion(currentActiveFlags)
            InputGuardState.stuckKeyHoldTracker.removeAll()
            InputGuardState.stuckFlagHoldTracker.removeAll()
            InputGuardState.baselineInitialized = true
        } else {
            // 清理已释放键码的连续按住计时（中断即清零）
            for trackedCode in Array(InputGuardState.stuckKeyHoldTracker.keys) where !rawPressed.contains(trackedCode) {
                InputGuardState.stuckKeyHoldTracker.removeValue(forKey: trackedCode)
            }
            for code in rawPressed where !InputGuardState.baselineStuckKeys.contains(code) {
                if let firstSeen = InputGuardState.stuckKeyHoldTracker[code] {
                    if now.timeIntervalSince(firstSeen) >= 30.0 && kbIdle >= 30.0 && !micRunning {
                        InputGuardState.baselineStuckKeys.insert(code)
                        InputGuardState.stuckKeyHoldTracker.removeValue(forKey: code)
                    }
                } else {
                    InputGuardState.stuckKeyHoldTracker[code] = now
                }
            }

            // 修饰键标志位同样仅在无间断持续 >= 30 秒且无键盘事件、未录音时才纳入粘滞基线
            for flag in InputGuardState.trackedModifierFlags {
                if !currentActiveFlags.contains(flag) {
                    InputGuardState.stuckFlagHoldTracker.removeValue(forKey: flag.rawValue)
                } else if !InputGuardState.baselineStuckFlags.contains(flag) {
                    if let firstSeen = InputGuardState.stuckFlagHoldTracker[flag.rawValue] {
                        if now.timeIntervalSince(firstSeen) >= 30.0 && kbIdle >= 30.0 && !micRunning {
                            InputGuardState.baselineStuckFlags.insert(flag)
                            InputGuardState.stuckFlagHoldTracker.removeValue(forKey: flag.rawValue)
                        }
                    } else {
                        InputGuardState.stuckFlagHoldTracker[flag.rawValue] = now
                    }
                }
            }
        }

        let activeKeys = rawPressed.subtracting(InputGuardState.baselineStuckKeys)
        let activeFlags = currentActiveFlags.subtracting(InputGuardState.baselineStuckFlags)
        return (activeKeys, activeFlags, InputGuardState.baselineStuckKeys)
    }

    /// 返回当前校准出的幽灵粘滞键码 CSV（供子进程 swarm-window-launcher 继承校准基线）
    static func stuckKeyCodesCSV() -> String {
        let (_, _, baseline) = inspectActiveKeysAndFlags(
            kbIdle: secondsSinceLastKeyboardInput(),
            micRunning: isAnyMicrophoneInputRunning(),
            now: Date()
        )
        return baseline.sorted().map { String($0) }.joined(separator: ",")
    }

    /// 检测全局是否有任意按键正在被按住（含 Fn/Globe、CapsLock、左右 Option/Command/Shift/Control 及所有普通键，均经过幽灵粘滞基线校准）
    static func isAnyKeyActivelyHeld() -> Bool {
        let (activeKeys, activeFlags, _) = inspectActiveKeysAndFlags(
            kbIdle: secondsSinceLastKeyboardInput(),
            micRunning: isAnyMicrophoneInputRunning(),
            now: Date()
        )
        return !activeKeys.isEmpty || !activeFlags.isEmpty
    }

    /// 全局键盘 + 语音输入静默护栏：无论当前前台是哪个 App，只要有按键按住、graceSeconds 秒内有键盘动静、或正在语音说话/刚说完 graceSeconds 秒内即返回 true
    static func isKeyboardActive(graceSeconds: TimeInterval = 5.0) -> Bool {
        let now = Date()
        let kbIdle = secondsSinceLastKeyboardInput()
        let micRunning = isAnyMicrophoneInputRunning()
        let (activeKeys, activeFlags, _) = inspectActiveKeysAndFlags(
            kbIdle: kbIdle,
            micRunning: micRunning,
            now: now
        )
        if !activeKeys.isEmpty || !activeFlags.isEmpty {
            return true
        }
        let overlayVisible = hasVisibleVoiceInputOverlay(windowList: nil)
        if evaluateVoiceInputActive(
            micRunning: micRunning,
            overlayVisible: overlayVisible,
            graceSeconds: graceSeconds,
            now: now
        ) {
            return true
        }
        return kbIdle < max(0.0, graceSeconds)
    }

    /// 快速检测目标应用当前打开窗口底部输入框是否已有未发送草稿（与 ChatInspector 共享完全一致的 Composer 优先遍历、不可见字符剥离及 placeholder 过滤）
    static func hasUnsentComposerDraft(in windows: [AXUIElement]) -> Bool {
        guard let composer = SwarmChatInspector.findBestComposer(
            in: windows,
            preferredWindow: nil,
            budget: 0.35,
            maxNodes: 320
        ) else {
            return false
        }
        return !composer.draftEmpty
    }

    /// 获取距离最近一次主动键鼠输入（按键按住、语音说话、键盘事件、鼠标点击/拖拽；不含被动 mouseMoved/scrollWheel）的秒数
    static func secondsSinceLastActiveInput() -> TimeInterval {
        let now = Date()
        let kbIdle = secondsSinceLastKeyboardInput()
        let micRunning = isAnyMicrophoneInputRunning()
        let (activeKeys, activeFlags, _) = inspectActiveKeysAndFlags(
            kbIdle: kbIdle,
            micRunning: micRunning,
            now: now
        )
        if !activeKeys.isEmpty || !activeFlags.isEmpty {
            return 0.0
        }
        let overlayVisible = hasVisibleVoiceInputOverlay(windowList: nil)
        if evaluateVoiceInputActive(
            micRunning: micRunning,
            overlayVisible: overlayVisible,
            graceSeconds: 5.0,
            now: now
        ) {
            return 0.0
        }
        return min(kbIdle, secondsSinceLastMouseClick())
    }

    /// 获取距离最近一次任意键鼠/语音操作（含按键按住、麦克风语音说话、键盘按下/抬起、修饰键、鼠标/滚轮）的秒数
    static func secondsSinceLastUserInput() -> TimeInterval {
        let activeIdle = secondsSinceLastActiveInput()
        if activeIdle == 0.0 {
            return 0.0
        }
        return min(activeIdle, secondsSinceLastPointerMotion())
    }

    private static func checkCursorOverVisibleWindow(
        _ windows: [AXUIElement],
        ownerPid: pid_t?,
        windowList: [[String: Any]]?
    ) -> Bool {
        guard !windows.isEmpty, let mouseLoc = CGEvent(source: nil)?.location else { return false }

        var matchesNonMinimizedCandidate = false
        for win in windows {
            if boolAttr(win, kAXMinimizedAttribute) == true { continue }
            if let f = frame(win), f.contains(mouseLoc) {
                matchesNonMinimizedCandidate = true
                break
            }
        }
        guard matchesNonMinimizedCandidate else { return false }

        var resolvedPid: pid_t? = (ownerPid != nil && ownerPid! > 0) ? ownerPid : nil
        if resolvedPid == nil {
            for win in windows {
                var pid: pid_t = 0
                if AXUIElementGetPid(win, &pid) == .success && pid > 0 {
                    resolvedPid = pid
                    break
                }
            }
        }

        let list = windowList ?? (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]])
        guard let list = list, !list.isEmpty else {
            return true
        }

        // CGWindowListCopyWindowInfo 严格按屏幕 Z-order 从前到后排列；命中首个可见正常/悬浮窗后即校验归属 PID（被他窗遮挡时返回 false）
        for w in list {
            let layer = (w[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if layer < 0 || layer >= 25 { continue }
            let alpha = (w[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if alpha <= 0.01 { continue }
            guard let bounds = w[kCGWindowBounds as String] as? [String: Any],
                  let bx = (bounds["X"] as? NSNumber)?.doubleValue,
                  let by = (bounds["Y"] as? NSNumber)?.doubleValue,
                  let bw = (bounds["Width"] as? NSNumber)?.doubleValue,
                  let bh = (bounds["Height"] as? NSNumber)?.doubleValue,
                  bw >= 10, bh >= 10 else {
                continue
            }
            let rect = CGRect(x: bx, y: by, width: bw, height: bh)
            if rect.contains(mouseLoc) {
                if let targetPid = resolvedPid {
                    let winPid = (w[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
                    return pid_t(winPid) == targetPid
                }
                return true
            }
        }
        return false
    }

    /// 判断鼠标指针当前是否悬停在目标应用的任一未被遮挡、未最小化可见窗口内（支持 Z-order 遮挡感知）
    static func isCursorOverAnyWindow(_ windows: [AXUIElement], ownerPid: pid_t? = nil) -> Bool {
        return checkCursorOverVisibleWindow(windows, ownerPid: ownerPid, windowList: nil)
    }

    struct InputGuardEvaluation {
        let userInteracting: Bool
        let reason: String
        let idleSeconds: TimeInterval
    }

    /// 纯决策函数：统一判定切页防打扰状态，将「后台空闲切换」与「前台阅读保护（支持 -1 永不抢切或长阈值）」解耦
    static func evaluateInputGuard(
        appIsActive: Bool,
        voiceActive: Bool,
        keyHeld: Bool,
        kbIdle: TimeInterval,
        effectiveGrace: TimeInterval,
        hasUnsentDraft: Bool,
        cursorOverVisibleWindow: Bool,
        activeInputIdle: TimeInterval,
        clickIdle: TimeInterval,
        pointerMotionIdle: TimeInterval,
        idleBeforeSwitchMs: Int,
        foregroundIdleBeforeSwitchMs: Int,
        respectForegroundGuard: Bool = true,
        foregroundActiveElapsed: TimeInterval? = nil
    ) -> InputGuardEvaluation {
        let idleSeconds: TimeInterval
        if keyHeld || voiceActive {
            idleSeconds = 0.0
        } else if cursorOverVisibleWindow {
            idleSeconds = min(activeInputIdle, pointerMotionIdle)
        } else {
            idleSeconds = activeInputIdle
        }

        let userInteracting: Bool
        let reason: String
        if voiceActive {
            userInteracting = true
            reason = "voice_active"
        } else if keyHeld {
            userInteracting = true
            reason = "key_held"
        } else if kbIdle < effectiveGrace {
            userInteracting = true
            reason = "keyboard_recent"
        } else if hasUnsentDraft {
            userInteracting = true
            reason = "unsent_draft"
        } else if respectForegroundGuard && appIsActive && foregroundIdleBeforeSwitchMs != 0 {
            if foregroundIdleBeforeSwitchMs < 0 {
                userInteracting = true
                reason = "foreground_app_active"
            } else {
                let fgThresholdSec = Double(foregroundIdleBeforeSwitchMs) / 1000.0
                let fgIdle = foregroundActiveElapsed.map { min(idleSeconds, max(0.0, $0)) } ?? idleSeconds
                if fgIdle < fgThresholdSec {
                    userInteracting = true
                    reason = "foreground_reading"
                } else {
                    userInteracting = false
                    reason = "idle"
                }
            }
        } else if idleBeforeSwitchMs > 0 {
            let thresholdSec = Double(idleBeforeSwitchMs) / 1000.0
            if cursorOverVisibleWindow && min(activeInputIdle, pointerMotionIdle) < thresholdSec {
                userInteracting = true
                reason = (clickIdle < thresholdSec) ? "mouse_click_in_window" : "cursor_active_in_window"
            } else if appIsActive && activeInputIdle < thresholdSec {
                // 当 Gemini 处于前台但鼠标在另一块屏幕/窗口外时，被动 mouseMoved/scrollWheel 绝不触发 user_interacting；仅主动点击/按键才计入
                userInteracting = true
                reason = "active_input_recent"
            } else {
                userInteracting = false
                reason = "idle"
            }
        } else {
            userInteracting = false
            reason = "idle"
        }

        return InputGuardEvaluation(
            userInteracting: userInteracting,
            reason: reason,
            idleSeconds: idleSeconds
        )
    }

    /// 单遍采集完整防打扰状态快照（每次调用最多触发 1 次 HID 扫描、1 次 CoreAudio 查询、1 次 CGWindowListCopyWindowInfo）
    static func captureInputGuardSnapshot(
        graceSeconds: TimeInterval = 5.0,
        appIsActive: Bool,
        idleBeforeSwitchMs: Int,
        foregroundIdleBeforeSwitchMs: Int = DEFAULT_FOREGROUND_IDLE_BEFORE_SWITCH_MS,
        respectForegroundGuard: Bool = true,
        foregroundActiveElapsed: TimeInterval? = nil,
        candidateWindows: [AXUIElement],
        ownerPid: pid_t,
        checkDraft: Bool = true
    ) -> InputGuardSnapshot {
        let now = Date()
        let effectiveGrace = max(0.0, graceSeconds)

        let kbIdle = secondsSinceLastKeyboardInput()
        let clickIdle = secondsSinceLastMouseClick()
        let pointerMotionIdle = secondsSinceLastPointerMotion()
        let activeInputIdle = min(kbIdle, clickIdle)

        let micRunning = isAnyMicrophoneInputRunning()
        let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        let overlayVisible = hasVisibleVoiceInputOverlay(windowList: windowList)
        let voiceActive = evaluateVoiceInputActive(
            micRunning: micRunning,
            overlayVisible: overlayVisible,
            graceSeconds: effectiveGrace,
            now: now
        )

        let (activeKeys, activeFlags, _) = inspectActiveKeysAndFlags(
            kbIdle: kbIdle,
            micRunning: micRunning,
            now: now
        )
        let keyHeld = !activeKeys.isEmpty || !activeFlags.isEmpty
        let keyboardActive = keyHeld || voiceActive || (kbIdle < effectiveGrace)

        let cursorOverVisibleWindow = checkCursorOverVisibleWindow(
            candidateWindows,
            ownerPid: ownerPid,
            windowList: windowList
        )

        let hasUnsentDraft: Bool
        if checkDraft && appIsActive && !candidateWindows.isEmpty {
            hasUnsentDraft = hasUnsentComposerDraft(in: candidateWindows)
        } else {
            hasUnsentDraft = false
        }

        let eval = evaluateInputGuard(
            appIsActive: appIsActive,
            voiceActive: voiceActive,
            keyHeld: keyHeld,
            kbIdle: kbIdle,
            effectiveGrace: effectiveGrace,
            hasUnsentDraft: hasUnsentDraft,
            cursorOverVisibleWindow: cursorOverVisibleWindow,
            activeInputIdle: activeInputIdle,
            clickIdle: clickIdle,
            pointerMotionIdle: pointerMotionIdle,
            idleBeforeSwitchMs: idleBeforeSwitchMs,
            foregroundIdleBeforeSwitchMs: foregroundIdleBeforeSwitchMs,
            respectForegroundGuard: respectForegroundGuard,
            foregroundActiveElapsed: foregroundActiveElapsed
        )

        return InputGuardSnapshot(
            idleSeconds: eval.idleSeconds,
            keyboardActive: keyboardActive,
            voiceActive: voiceActive,
            hasUnsentDraft: hasUnsentDraft,
            cursorOverVisibleWindow: cursorOverVisibleWindow,
            userInteracting: eval.userInteracting,
            reason: eval.reason
        )
    }
}
