import Foundation

enum DecisionGate: Equatable {
    case send, wait, expired, interrupted, changed, timedOut

    static func check(remaining: TimeInterval, interrupted: Bool, current: Bool,
                      active: Bool, elapsed: Duration) -> Self {
        if remaining <= 0 { return .expired }
        if interrupted { return .interrupted }
        if !current { return .changed }
        if elapsed >= .seconds(12) { return .timedOut }
        return active ? .send : .wait
    }
}
