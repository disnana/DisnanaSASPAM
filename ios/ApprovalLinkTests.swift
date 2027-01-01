import Foundation

@main struct LinkTests {
    @MainActor static func main() async throws {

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
