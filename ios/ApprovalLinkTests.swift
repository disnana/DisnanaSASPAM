import Foundation

@main struct LinkTests {
    @MainActor static func main() async throws {
        let anchor = NSObject()
        var attempts = 0
        let ready = try await PresentationReadiness.wait {
            attempts += 1
            return attempts == 3 ? anchor : nil
        }
        precondition(ready === anchor && attempts == 3)
        let missing: NSObject? = try await PresentationReadiness.wait(timeout: .milliseconds(1)) { nil }
        precondition(missing == nil)
        let cancelled = Task { @MainActor in
            let _: NSObject? = try await PresentationReadiness.wait { nil }
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            preconditionFailure("Cancelled presentation resumed")
        } catch is CancellationError {}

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
