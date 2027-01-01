import Foundation

@main struct LinkTests {
    @MainActor static func main() async throws {
        let assets = URL(fileURLWithPath: "integrations/mobile")
        for script in [false, true] {
            let file = assets.appendingPathComponent(script ? "security-key.js" : "security-key.html")
            let data = try Data(contentsOf: file)
            let type = script ? "text/javascript" : "text/html"
            precondition(AuthenticationPage.accepts(script: script, mime: type, data: data))
            precondition(!AuthenticationPage.accepts(script: script, mime: "text/plain", data: data))
            precondition(!AuthenticationPage.accepts(script: script, mime: type, data: Data("proxy".utf8)))
        }
        precondition(AuthenticationPage.retry(.networkConnectionLost))
        precondition(!AuthenticationPage.retry(.serverCertificateUntrusted))
        precondition(AuthenticationPage.guidance(host: "a.b.ts.net", code: .cannotFindHost).contains("MagicDNS"))
        precondition(!AuthenticationPage.guidance(host: "a.example.org", code: .cannotFindHost).contains("Tailscale"))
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
