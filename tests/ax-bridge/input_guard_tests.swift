import Foundation

var passed = 0
var failed = 0

func check(_ name: String, _ cond: @autoclosure () -> Bool, _ msg: String) {
    if cond() {
        passed += 1
    } else {
        failed += 1
        fputs("FAIL [\(name)]: \(msg)\n", stderr)
    }
}

// 1. Config defaults & normalization
do {
    let cfg = Config()
    check("IG-01 default foreground_idle_before_switch_ms", cfg.foregroundIdleBeforeSwitchMs == -1, "expected -1, got \(cfg.foregroundIdleBeforeSwitchMs)")
    check("IG-02 default idle_before_switch_ms", cfg.idleBeforeSwitchMs == 5000, "expected 5000, got \(cfg.idleBeforeSwitchMs)")

    var fc = FileConfig.defaultTemplate()
    fc.foreground_idle_before_switch_ms = -99
    var c1 = Config()
    c1.apply(fc)
    check("IG-03 negative normalization", c1.foregroundIdleBeforeSwitchMs == -1, "expected -1, got \(c1.foregroundIdleBeforeSwitchMs)")

    fc.foreground_idle_before_switch_ms = 30000
    c1.apply(fc)
    check("IG-04 positive 30000 preserved", c1.foregroundIdleBeforeSwitchMs == 30000, "expected 30000, got \(c1.foregroundIdleBeforeSwitchMs)")

    fc.foreground_idle_before_switch_ms = 0
    c1.apply(fc)
    check("IG-05 zero preserved", c1.foregroundIdleBeforeSwitchMs == 0, "expected 0, got \(c1.foregroundIdleBeforeSwitchMs)")
}

// 2. Foreground-never-switch mode (-1)
do {
    let fgPaused = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 120.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 120.0,
        clickIdle: 120.0,
        pointerMotionIdle: 120.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: -1,
        respectForegroundGuard: true,
        foregroundActiveElapsed: 120.0
    )
    check("IG-06 foreground -1 blocks switch even when idle 120s", fgPaused.userInteracting && fgPaused.reason == "foreground_app_active", "got interacting=\(fgPaused.userInteracting), reason=\(fgPaused.reason)")

    let bgReady = AXHelper.evaluateInputGuard(
        appIsActive: false,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 6.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 6.0,
        clickIdle: 6.0,
        pointerMotionIdle: 6.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: -1,
        respectForegroundGuard: true,
        foregroundActiveElapsed: nil
    )
    check("IG-07 background allows switch after 5s even when foreground=-1", !bgReady.userInteracting && bgReady.reason == "idle", "got interacting=\(bgReady.userInteracting), reason=\(bgReady.reason)")

    let bgHover = AXHelper.evaluateInputGuard(
        appIsActive: false,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 10.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: true,
        activeInputIdle: 10.0,
        clickIdle: 10.0,
        pointerMotionIdle: 2.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: -1,
        respectForegroundGuard: true,
        foregroundActiveElapsed: nil
    )
    check("IG-08 background cursor hover over visible Gemini pauses switch", bgHover.userInteracting && bgHover.reason == "cursor_active_in_window", "got interacting=\(bgHover.userInteracting), reason=\(bgHover.reason)")
}

// 3. Return-target exemption (must never deadlock on B when Gemini becomes active)
do {
    let returnOk = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 8.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 8.0,
        clickIdle: 8.0,
        pointerMotionIdle: 8.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: -1,
        respectForegroundGuard: false,
        foregroundActiveElapsed: nil
    )
    check("IG-09 pendingReturnTarget exempts foreground -1 when user is idle", !returnOk.userInteracting && returnOk.reason == "idle", "got interacting=\(returnOk.userInteracting), reason=\(returnOk.reason)")

    let returnBlockedByClick = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 10.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: true,
        activeInputIdle: 1.0,
        clickIdle: 1.0,
        pointerMotionIdle: 1.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: -1,
        respectForegroundGuard: false,
        foregroundActiveElapsed: nil
    )
    check("IG-10 pendingReturnTarget still respects active mouse click", returnBlockedByClick.userInteracting && returnBlockedByClick.reason == "mouse_click_in_window", "got interacting=\(returnBlockedByClick.userInteracting), reason=\(returnBlockedByClick.reason)")
}

// 4. Foreground 30s reading guard & newly-activated grace
do {
    let reading12s = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 12.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 12.0,
        clickIdle: 12.0,
        pointerMotionIdle: 12.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: 30000,
        respectForegroundGuard: true,
        foregroundActiveElapsed: 12.0
    )
    check("IG-11 foreground 30s pauses at 12s idle", reading12s.userInteracting && reading12s.reason == "foreground_reading", "got interacting=\(reading12s.userInteracting), reason=\(reading12s.reason)")

    let justFocused = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 60.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 60.0,
        clickIdle: 60.0,
        pointerMotionIdle: 60.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: 30000,
        respectForegroundGuard: true,
        foregroundActiveElapsed: 4.0
    )
    check("IG-12 newly focused Gemini gets full 30s reading window", justFocused.userInteracting && justFocused.reason == "foreground_reading", "got interacting=\(justFocused.userInteracting), reason=\(justFocused.reason)")

    let idle35s = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 35.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 35.0,
        clickIdle: 35.0,
        pointerMotionIdle: 35.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: 30000,
        respectForegroundGuard: true,
        foregroundActiveElapsed: 35.0
    )
    check("IG-13 foreground 30s unlocks after 35s", !idle35s.userInteracting && idle35s.reason == "idle", "got interacting=\(idle35s.userInteracting), reason=\(idle35s.reason)")
}

// 5. Rapid mode (0 -> uses 5s for both)
do {
    let rapid6s = AXHelper.evaluateInputGuard(
        appIsActive: true,
        voiceActive: false,
        keyHeld: false,
        kbIdle: 6.0,
        effectiveGrace: 5.0,
        hasUnsentDraft: false,
        cursorOverVisibleWindow: false,
        activeInputIdle: 6.0,
        clickIdle: 6.0,
        pointerMotionIdle: 6.0,
        idleBeforeSwitchMs: 5000,
        foregroundIdleBeforeSwitchMs: 0,
        respectForegroundGuard: true,
        foregroundActiveElapsed: 6.0
    )
    check("IG-14 foreground 0 uses 5s threshold", !rapid6s.userInteracting && rapid6s.reason == "idle", "got interacting=\(rapid6s.userInteracting), reason=\(rapid6s.reason)")
}

print("INPUT GUARD TESTS: \(passed) passed, \(failed) failed (total \(passed + failed))")
if failed > 0 {
    exit(1)
}
