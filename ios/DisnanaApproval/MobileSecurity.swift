import Foundation
#if os(iOS)
import AuthenticationServices
import CryptoKit
import LocalAuthentication
import Security
import UIKit

enum MobileError: LocalizedError {
    case page(String)
    case invalidInvite, storage(OSStatus), biometrics, missingKey, invalidCredential, noWindow
    case network(Int), unexpectedReply, expired, alreadyRegistered, browserUnavailable, unsupportedKeyManagement

    var errorDescription: String? {
        switch self {
        case .page(let message): message
        case .invalidInvite: "このアプリの承認サーバー向けの招待を貼り付けてください。"
        case .storage(let status): "端末のキーチェーンを操作できませんでした（\(status)）。"
        case .biometrics: "Face IDまたはTouch IDを登録し、利用できる状態にしてください。"
        case .missingKey: "端末鍵を利用できません。管理者に連絡してください。"
        case .invalidCredential: "登録した外付けセキュリティキーを使用してください。"
        case .noWindow: "YubiKey認証画面を表示できませんでした。SSH承認の画面に戻り、もう一度お試しください。"
        case .network(403): "サーバーが要求を拒否しました。登録状態、権限、承認期限を確認してください。"
        case .network(let status): "承認サーバーに接続できませんでした（HTTP \(status)）。"
        case .unexpectedReply: "承認サーバーの応答を確認できませんでした。"
        case .expired: "このSSH要求は期限切れです。"
        case .alreadyRegistered: "この承認サーバーはすでに登録されています。"
        case .browserUnavailable: "認証画面を開けませんでした。アプリを開き直してください。"
        case .unsupportedKeyManagement: "このサーバーのキー管理機能を確認できません。"
        }
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL value: String) {
        let standard = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = standard + String(repeating: "=", count: (4 - standard.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), data.base64URL == value else { return nil }
        self = data
    }
}

func digest(_ fields: String...) -> Data {
    var input = Data()
    for field in fields {
        let bytes = Data(field.utf8)
        input.append(contentsOf: "\(bytes.count):".utf8)
        input.append(bytes)
    }
    return Data(SHA256.hash(data: input))
}

struct Invitation: Decodable {
    let origin: String
    let pairID: String
    let ticket: String
    let rpID: String?

    enum CodingKeys: String, CodingKey {
        case origin, ticket
        case pairID = "pair_id"
        case rpID = "rp_id"
    }

    static func parse(_ text: String) throws -> Invitation {
        guard let invite = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              let host = URL(string: invite.origin)?.host, host.utf8.count <= 253,
              invite.rpID == nil || invite.rpID == host,
              invite.origin == "https://\(host)",
              host.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$"#,
                         options: .regularExpression) != nil,
              UUID(uuidString: invite.pairID) != nil,
              Data(base64URL: invite.ticket)?.count == 32 else { throw MobileError.invalidInvite }
        return invite
    }
}

#endif

struct Enrollment: Hashable, Codable, Sendable, Identifiable {
    let origin: String
    let pairID: String
    let token: String
    let credentialID: String
    let fingerprint: String

    var id: String { pairID }
    var host: String { String(origin.dropFirst("https://".count)) }
    var usesTailnet: Bool { host.hasSuffix(".ts.net") }
    var displayName: String {
        guard usesTailnet, let separator = host.firstIndex(of: ".") else { return host }
        return String(host[..<separator])
    }
}

struct FIDOKey: Decodable, Identifiable, Hashable, Sendable {
    let id: String
    let label: String
}

struct SSHRequest: Decodable, Identifiable, Hashable, Sendable {
    let requestID: String
    let serverName: String
    let user: String
    let remoteHost: String
    let expiresUnix: Int64

    var id: String { requestID }
    var deadline: Date { Date(timeIntervalSince1970: TimeInterval(expiresUnix)) }

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case serverName = "server_name"
        case user
        case remoteHost = "remote_host"
        case expiresUnix = "expires_unix"
    }

    #if os(iOS)
    func challenge(for enrollment: Enrollment) -> Data {
        digest("saspam-approve-v1", enrollment.origin, enrollment.pairID, requestID, serverName,
               user, remoteHost, String(expiresUnix))
    }
    #endif
}

#if os(iOS)
enum KeyStore {
    private static let profile: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "DisnanaSASPAM",
        kSecAttrAccount as String: "MobileEnrollment"
    ]

    private static func tag(_ pairID: String) -> Data {
        Data("DisnanaSASPAM.approval.\(pairID)".utf8)
    }

    static func makeKey(pairID: String) throws -> SecKey {
        var error: Unmanaged<CFError>?
        guard let control = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly,
            [.privateKeyUsage, .biometryCurrentSet], &error
        ) else { throw MobileError.biometrics }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tag(pairID),
                kSecAttrAccessControl as String: control
            ]
        ]
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            if let error { throw error.takeRetainedValue() as Error }
            throw MobileError.missingKey
        }
        return key
    }

    static func publicKey(_ key: SecKey) throws -> Data {
        guard let publicKey = SecKeyCopyPublicKey(key),
              let data = SecKeyCopyExternalRepresentation(publicKey, nil) else { throw MobileError.missingKey }
        return data as Data
    }

    static func sign(_ payload: Data, pairID: String,
                     reason: String = "DisnanaSASPAMの端末鍵で署名") async throws -> Data {
        let context = LAContext()
        defer { context.invalidate() }
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil) else {
            throw MobileError.biometrics
        }
        context.localizedFallbackTitle = ""
        guard try await context.evaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, localizedReason: reason) else {
            throw MobileError.biometrics
        }
        let filter: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: tag(pairID),
            kSecUseAuthenticationContext as String: context,
            kSecReturnRef as String: true
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(filter as CFDictionary, &item)
        guard status == errSecSuccess, let item, CFGetTypeID(item) == SecKeyGetTypeID() else {
            throw MobileError.missingKey
        }
        let key = item as! SecKey
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256,
                                                    payload as CFData, &error) else {
            if let error { throw error.takeRetainedValue() as Error }
            throw MobileError.missingKey
        }
        return signature as Data
    }

    static func randomToken() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = bytes.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard status == errSecSuccess else { throw MobileError.storage(status) }
        return Data(bytes)
    }

    static func load() throws -> [Enrollment] {
        var filter = profile
        filter[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(filter as CFDictionary, &item)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let data = item as? Data else { throw MobileError.storage(status) }
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode(Enrollment.self, from: data) { return [legacy] }
        return try decoder.decode([Enrollment].self, from: data)
    }

    static func save(_ enrollment: Enrollment) throws {
        let existing = try load()
        guard !existing.contains(where: { $0.origin == enrollment.origin || $0.id == enrollment.id }) else {
            throw MobileError.alreadyRegistered
        }
        try saveAll(existing + [enrollment])
    }

    private static func saveAll(_ enrollments: [Enrollment]) throws {
        let data = try JSONEncoder().encode(enrollments)
        let update = [kSecValueData as String: data]
        var status = SecItemUpdate(profile as CFDictionary, update as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = profile
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly
            attributes[kSecValueData as String] = data
            status = SecItemAdd(attributes as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw MobileError.storage(status) }
    }

    static func deleteKey(pairID: String) throws {
        let filter: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: tag(pairID)
        ]
        let status = SecItemDelete(filter as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw MobileError.storage(status) }
    }

    static func forget(_ enrollment: Enrollment) throws {
        let remaining = try load().filter { $0.id != enrollment.id }
        try deleteKey(pairID: enrollment.pairID)
        try saveAll(remaining)
    }
}

struct BrowserCredential: Decodable {
    let id: String
    let rawId: String
    let type: String
    let response: [String: String]

    var json: [String: Any] {
        ["id": id, "rawId": rawId, "type": type, "response": response]
    }
}

@MainActor
final class KeyCeremony: NSObject, ASWebAuthenticationPresentationContextProviding {
    private static let callbackScheme = "disnana-saspam-key"
    private let window: UIWindow
    private var session: ASWebAuthenticationSession?
    private var completion: CheckedContinuation<URL, Error>?

    init(window: UIWindow) {
        self.window = window
    }

    func perform(origin: String, challenge: Data, registrationID: String? = nil,
                 credentials: [String] = []) async throws -> BrowserCredential {
        guard var components = URLComponents(string: origin + AuthenticationPage.path) else {
            throw MobileError.invalidInvite
        }
        let state = try KeyStore.randomToken().base64URL
        let mode = registrationID == nil ? "get" : "create"
        let handle = registrationID.map { Data($0.utf8).base64URL } ?? credentials.first ?? ""
        let keys = credentials.joined(separator: ",")
        components.fragment = "mode=\(mode)&challenge=\(challenge.base64URL)&handle=\(handle)&keys=\(keys)&state=\(state)"
        guard let url = components.url else { throw MobileError.invalidInvite }
        defer { session = nil }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            completion = continuation
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: Self.callbackScheme) { [weak self] url, error in
                Task { @MainActor in
                    if let error { self?.finish(.failure(error)) }
                    else if let url { self?.finish(.success(url)) }
                    else { self?.finish(.failure(MobileError.invalidCredential)) }
                }
            }
            self.session = session
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = true
            if !session.start() { finish(.failure(MobileError.browserUnavailable)) }
        }

        guard callback.scheme == Self.callbackScheme,
              callback.host == "credential", callback.path.isEmpty,
              let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              items.count == 2,
              items.first(where: { $0.name == "state" })?.value == state,
              let encoded = items.first(where: { $0.name == "result" })?.value,
              encoded.utf8.count <= 10_000, let data = Data(base64URL: encoded),
              let credential = try? JSONDecoder().decode(BrowserCredential.self, from: data),
              credential.type == "public-key", credential.rawId == credential.id,
              Data(base64URL: credential.id)?.isEmpty == false,
              (registrationID == nil ? credentials.contains(credential.id) : !credentials.contains(credential.id))
        else { throw MobileError.invalidCredential }
        return credential
    }

    private func finish(_ result: Result<URL, Error>) {
        let pending = completion
        completion = nil
        pending?.resume(with: result)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor { window }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum ApprovalAPI {
    struct Reply: Decodable {
        let ok: Bool
        let status: String?
        let requests: [SSHRequest]?
        let keys: [FIDOKey]?
        let keyVersion: Int?
        let keyDeadline: Int64?

        enum CodingKeys: String, CodingKey {
            case ok, status, requests, keys
            case keyVersion = "key_version"
            case keyDeadline = "key_deadline"
        }
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
    // Only fetch public assets. Never retry a registration, assertion or signed POST.
    static func checkPage(_ origin: String) async throws {
        guard let url = URL(string: origin + AuthenticationPage.path), url.scheme == "https",
              let host = url.host else { throw MobileError.invalidInvite }
        for attempt in 0...1 {
            do {
                async let html: Void = checkAsset(url, script: false)
                async let js: Void = checkAsset(url.appendingPathExtension("js"), script: true)
                _ = try await (html, js)
                try Task.checkCancellation()
                return
            } catch let error as URLError {
                try Task.checkCancellation()
                if attempt == 0 && AuthenticationPage.retry(error.code) {
                    try await Task.sleep(for: .milliseconds(550))
                    continue
                }
                throw MobileError.page(AuthenticationPage.guidance(host: host, code: error.code))
            }
        }
    }

    private static func checkAsset(_ url: URL, script: Bool) async throws {
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 5)
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let reply = response as? HTTPURLResponse, reply.url == url else {
            throw MobileError.unexpectedReply
        }
        let advice = (url.host?.hasSuffix(".ts.net") == true ? "Tailscale Serve" : "HTTPSの転送先")
            + "と saspam-mobile-gateway を確認してください。"
        guard reply.statusCode == 200 else {
            throw MobileError.page("認証ページに接続できません（HTTP \(reply.statusCode)）。" + advice)
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < 65536 else { throw MobileError.unexpectedReply }
            data.append(byte)
        }
        guard AuthenticationPage.accepts(script: script, mime: reply.mimeType, data: data) else {
            throw MobileError.page("SSH承認用のページを取得できません。" + advice)
        }
    }


    static func post(_ action: String, origin: String, body: [String: Any]) async throws -> Reply {
        guard let url = URL(string: "\(origin)/mobile/v1/\(action)") else { throw MobileError.invalidInvite }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw MobileError.unexpectedReply }
        guard response.statusCode == 200 else { throw MobileError.network(response.statusCode) }
        let result = try JSONDecoder().decode(Reply.self, from: data)
        guard result.ok else { throw MobileError.unexpectedReply }
        return result
    }
}
#endif
