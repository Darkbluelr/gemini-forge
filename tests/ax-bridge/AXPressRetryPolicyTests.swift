import Foundation

@main
struct AXPressRetryPolicyTests {
    static func main() {
        expect(AXPressRetryPolicy.delayAfterPressFailure(count: 1) == 700, "first transient failure retries promptly")
        expect(AXPressRetryPolicy.delayAfterPressFailure(count: 2) == 1_500, "second transient failure backs off")
        expect(AXPressRetryPolicy.delayAfterPressFailure(count: 3) == 10_100, "repeated failures wait past the 10 second circuit cooldown")
        expect(AXPressRetryPolicy.delayAfterPressFailure(count: 8) == 10_100, "later failures remain bounded by the same cooldown")

        expect(AXPressRetryPolicy.missingButtonRetryDelay(scansAfterSwitch: 4, elapsed: 10) == nil, "missing button retry requires enough scans")
        expect(AXPressRetryPolicy.missingButtonRetryDelay(scansAfterSwitch: 5, elapsed: 5.9) == nil, "missing button retry requires the elapsed-time limit")
        expect(AXPressRetryPolicy.missingButtonRetryDelay(scansAfterSwitch: 5, elapsed: 6) == 45_000, "unmatched flagged sessions retry after 45 seconds")

        print("AXPressRetryPolicy tests passed")
    }

    private static func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }
}
