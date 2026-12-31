import Foundation

// Routing hints only. Never derive an API endpoint or approval proof from a link.
enum ApprovalLink: Equatable {
    case inbox
    case request(UUID)

    init?(_ url: URL) {
        let raw = url.absoluteString
        if raw == "disnana-saspam://inbox" { self = .inbox; return }
        let prefix = "disnana-saspam://request/"
        guard raw.hasPrefix(prefix),
              let id = UUID(uuidString: String(raw.dropFirst(prefix.count))),
              raw == prefix + id.uuidString.lowercased() else { return nil }
        self = .request(id)
    }

    func uniqueIndex(in ids: [String]) -> Int? {
        guard case let .request(id) = self else { return nil }
        let matches = ids.indices.filter { ids[$0] == id.uuidString.lowercased() }
        return matches.count == 1 ? matches[0] : nil
    }
}
