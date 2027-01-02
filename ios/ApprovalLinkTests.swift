import Foundation

@main struct LinkTests {
    @MainActor static func main() async throws {

        func gate(_ seconds: Int, active: Bool = true, interrupted: Bool = false,
                  current: Bool = true, remaining: Double = 30) -> DecisionGate {
            DecisionGate.check(remaining: remaining, interrupted: interrupted,
                               current: current, active: active, elapsed: .seconds(seconds))
        }
        precondition(gate(2, active:false) == .wait)
        precondition(gate(3) == .send)
        precondition(gate(3, interrupted:true) == .interrupted)
        precondition(gate(3, current:false) == .changed)
        precondition(gate(3, remaining:0) == .expired)
        precondition(gate(12, active:false) == .timedOut)
        precondition(gate(13) == .timedOut)
        let first = UUID().uuidString.lowercased()
        let second = UUID().uuidString.lowercased()
        let prefix = "disnana-saspam://request/"
        let target = ApprovalLink(URL(string: prefix + second)!)!
        precondition(target.uniqueIndex(in: [first, second]) == 1)
        precondition(target.uniqueIndex(in: [first]) == nil)
        precondition(target.uniqueIndex(in: [second, second]) == nil)
        precondition(ApprovalLink(URL(string: "disnana-saspam://inbox")!) == .inbox)
        for raw in [prefix + second + "?approve=1", prefix + "bad", prefix + second + "/other",
                    "https://request/" + second, prefix + first + "#fragment"] {
            precondition(ApprovalLink(URL(string: raw)!) == nil)
        }
    }
}
