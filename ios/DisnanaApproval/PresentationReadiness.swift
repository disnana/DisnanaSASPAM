import Foundation

/// Face ID can return while UIKit is still reactivating the originating scene.
/// Keep waiting bounded and never substitute another scene's window.
@MainActor
enum PresentationReadiness {
    static func wait<Anchor: AnyObject>(
        timeout: Duration = .seconds(5),
        resolve: () -> Anchor?
    ) async throws -> Anchor? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        repeat {
            try Task.checkCancellation()
            if let anchor = resolve() { return anchor }
            try await Task.sleep(for: .milliseconds(50))
        } while clock.now < deadline
        return nil
    }
}

enum AuthenticationPage {
    static let path = "/mobile/v1/security-key"
    static func accepts(script: Bool, mime: String?, data: Data) -> Bool {
        guard let content = String(data: data, encoding: .utf8) else { return false }
        if script {
            return (mime == "text/javascript" || mime == "application/javascript")
                && content.contains("navigator.credentials.create")
                && content.contains("navigator.credentials.get")
        }
        return mime == "text/html" && content.contains(path + ".js")
            && content.contains("id=\"security-key\"")
    }

    static func retry(_ code: URLError.Code) -> Bool {
        [.cannotFindHost, .dnsLookupFailed, .networkConnectionLost, .cannotConnectToHost,
         .timedOut, .notConnectedToInternet].contains(code)
    }

    static func guidance(host: String, code: URLError.Code) -> String {
        let tail = host.hasSuffix(".ts.net")
        let route = tail ? "SideStore用VPNを切り、同じTailscaleネットワークに接続してください。" : "接続先とネットワークを確認してください。"
        switch code {
        case .cannotFindHost, .dnsLookupFailed:
            return "\(host) の名前を解決できません。\(route)" + (tail ? "MagicDNSも確認してください。" : "")
        case .secureConnectionFailed, .serverCertificateHasBadDate, .serverCertificateUntrusted,
             .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
            return "\(host) のHTTPS接続を検証できません。証明書と端末の時刻を確認してください。"
        default:
            return "\(host) に接続できません。\(route)" + (tail ? "接続済みならサーバーのTailscale Serveと443番へのアクセス権を確認してください。" : "")
        }
    }
}
