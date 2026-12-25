import Foundation

/// Bounded retry delays for transient accessibility misses.
enum AXPressRetryPolicy {
    static let pressFailureCooldownMs = 10_000
    static let missingButtonRetryDelayMs = 45_000

    static func delayAfterPressFailure(count: Int) -> Int {
        switch count {
        case ...1:
            return 700
        case 2:
            return 1_500
        default:
            return pressFailureCooldownMs + 100
        }
    }

    static func missingButtonRetryDelay(scansAfterSwitch: Int, elapsed: TimeInterval) -> Int? {
        guard scansAfterSwitch >= 5, elapsed >= 6.0 else { return nil }
        return missingButtonRetryDelayMs
    }
}
