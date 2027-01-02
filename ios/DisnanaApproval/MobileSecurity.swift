import UIKit
import Foundation
import CryptoKit
import LocalAuthentication
import Security
import Network

struct DecisionExpired: LocalizedError {
    var errorDescription: String? { "承認期限が切れたため送信しませんでした。接続元で再度要求してください。" }
}

struct Issue: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}
enum MobileError {
    static let biometrics = Issue("Face IDを利用できません。設定とロック状態を確認してください。")
    static let missingKey = Issue("端末鍵を利用できません。Face IDを変更した場合は再登録してください。")
    static let alreadyRegistered = Issue("このサーバーは登録済みです。")
    static func storage(_ code: OSStatus) -> Issue { Issue("端末鍵の保存領域を利用できません（\(code)）。") }
}

struct Invitation: Codable, Hashable {
    let ip: String
    let port: UInt16
    let pin: String
    let name: String
    let pair_id: String
    let ticket: String
    var origin: String { "\(ip):\(port)" }
    static func parse(_ text: String) throws -> Invitation {
        guard text.utf8.count <= 4096,
              let i = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              let address = IPv4Address(i.ip), address.rawValue[0] == 100,
              (64...127).contains(address.rawValue[1]), i.port > 0,
              i.ip == address.rawValue.map({String($0)}).joined(separator: "."),
              i.name.range(of: #"^[a-zA-Z0-9._-]{1,100}$"#, options:.regularExpression) != nil,
              UUID(uuidString:i.pair_id)?.uuidString.lowercased() == i.pair_id,
              Data(base64URL:i.pin)?.count == 32, Data(base64URL:i.ticket)?.count == 32
        else { throw Issue("新しいiPhone連携用のQRまたは招待JSONを使用してください。") }
        return i
    }
}
struct Enrollment: Identifiable, Hashable, Codable {
    let server: Invitation
    let token: String
    let fingerprint: String
    var origin: String { server.origin }
    var pairID: String { server.pair_id }
    var id: String { pairID }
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

enum KeyStore {
    private static let profile: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "DisnanaSASPAM",
        kSecAttrAccount as String: "NativeEnrollmentV2"
    ]

    private static func tag(_ pairID: String) -> Data {
        Data("DisnanaSASPAM.native.\(pairID)".utf8)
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
        guard context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil), context.biometryType == .faceID else {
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


struct Reply: Decodable {
    let ok: Bool
    let requests: [SSHRequest]?
    let status: String?
}

// One connection per request. Only the exact leaf certificate in the
// administrator's QR is a trust anchor. Never fall back to system trust.
final class Exchange: @unchecked Sendable {
    private let queue = DispatchQueue(label:"com.disnana.approval.tls")
    private let connection: NWConnection
    private var result: CheckedContinuation<Reply, Error>?
    private var buffer = Data()

    private init(_ host: Invitation) {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv13)
        let pin = host.pin
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, trust, finish in
            let value = sec_trust_copy_ref(trust).takeRetainedValue()
            guard let chain = SecTrustCopyCertificateChain(value) as? [SecCertificate],
                  let leaf = chain.first else { finish(false); return }
            finish(Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)).base64URL == pin)
        }, queue)
        connection = NWConnection(host: .ipv4(IPv4Address(host.ip)!),
            port: NWEndpoint.Port(rawValue:host.port)!, using:NWParameters(tls:tls))
    }
    private func end(_ response: Result<Reply,Error>) {
        guard let continuation = result else { return }
        result = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: response)
    }
    private func receive() {
        connection.receive(minimumIncompleteLength:1, maximumLength:65536) { data,_,done,error in
            if let data { self.buffer.append(data) }
            guard self.buffer.count <= 65536 else { self.end(.failure(Issue("応答が大きすぎます。"))); return }
            if self.buffer.last == 10, let reply = try? JSONDecoder().decode(Reply.self, from:self.buffer) {
                self.end(reply.ok ? .success(reply) : .failure(Issue("サーバーが要求を拒否しました。端末の有効化と承認期限を確認してください。")))
            } else if done || error != nil {
                self.end(.failure(Issue("サーバーからの応答を確認できません。")))
            } else { self.receive() }
        }
    }
    static func send(_ host: Invitation, _ body: [String:Any]) async throws -> Reply {
        let call = Exchange(host)
        let data = try JSONSerialization.data(withJSONObject:body) + Data([10])
        return try await withCheckedThrowingContinuation { continuation in
            call.queue.async {
                call.result = continuation
                call.connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        call.connection.send(content:data, completion:.contentProcessed { error in
                            if error != nil { call.end(.failure(Issue("送信できませんでした。"))) }
                            else { call.receive() }
                        })
                    case .failed:
                        call.end(.failure(Issue("接続できません。Tailscaleとサーバー証明書を確認してください。")))
                    default: break
                    }
                }
                call.queue.asyncAfter(deadline:.now()+10) { call.end(.failure(Issue("接続がタイムアウトしました。"))) }
                call.connection.start(queue:call.queue)
            }
        }
    }
}

extension Enrollment {
    static func register(_ i: Invitation) async throws -> Enrollment {
        guard try !KeyStore.load().contains(where: { $0.origin == i.origin || $0.id == i.pair_id }) else {
            throw MobileError.alreadyRegistered
        }
        let key = try KeyStore.makeKey(pairID:i.pair_id)
        do {
            let device = try KeyStore.publicKey(key).base64URL
            let token = try KeyStore.randomToken()
            let hash = Data(SHA256.hash(data:token)).base64URL
            let payload = digest("saspam-enroll-v2", i.pin, i.pair_id, i.ticket, device, hash)
            let sig = try await KeyStore.sign(payload, pairID:i.pair_id, reason:"\(i.name) にこのiPhoneを登録")
            _ = try await Exchange.send(i, ["action":"enroll","body":["pair_id":i.pair_id,
                "ticket":i.ticket,"device":device,"token_hash":hash,"device_signature":sig.base64URL]])
            let server = Invitation(ip:i.ip,port:i.port,pin:i.pin,name:i.name,pair_id:i.pair_id,ticket:"")
            let printID = digest("saspam-pair-v2",i.pin,i.pair_id,device,hash).map { String(format:"%02x",$0) }.joined()
            let pair = Enrollment(server:server,token:token.base64URL,fingerprint:printID)
            try KeyStore.save(pair)
            return pair
        } catch {
            try? KeyStore.deleteKey(pairID:i.pair_id)
            throw error
        }
    }
    func pending() async throws -> [SSHRequest] {
        let reply = try await Exchange.send(server, ["action":"pending","pair_id":id,"token":token])
        guard let requests = reply.requests else { throw Issue("承認一覧を取得できません。") }
        return requests.filter { $0.deadline > Date() }
    }
    @MainActor func decide(_ r: SSHRequest, allow: Bool, gate: @MainActor (Duration) -> DecisionGate) async throws -> String {
        guard r.deadline > Date() else { throw DecisionExpired() }
        let action = allow ? "approve" : "deny"
        let payload = digest("saspam-decision-v2",server.pin,id,action,r.id,r.serverName,r.user,r.remoteHost,String(r.expiresUnix))
        let sig = try await KeyStore.sign(payload,pairID:id,reason:"\(r.user)@\(r.serverName) へのSSH接続を" + (allow ? "承認" : "拒否"))
        // Face ID can temporarily deactivate the scene. Never resume across backgrounding.
        let start = ContinuousClock.now
        foreground: while true {
            try Task.checkCancellation()
            switch gate(start.duration(to: .now)) {
            case .send: break foreground
            case .wait: try await Task.sleep(for:.milliseconds(100))
            case .expired: throw DecisionExpired()
            case .interrupted: throw Issue("アプリがバックグラウンドに移ったため送信を中止しました。もう一度本人確認してください。")
            case .changed: throw Issue("確認中の要求が変わったため送信を中止しました。一覧を更新してください。")
            case .timedOut: throw Issue("Face ID後に画面が復帰しなかったため送信を中止しました。もう一度本人確認してください。")
            }
        }
        let proof = ["pair_id":id,"token":token,"device_signature":sig.base64URL]
        let reply = try await Exchange.send(server,["action":action,"request_id":r.id,"proof":proof])
        guard let status = reply.status, (allow ? ["approved","pending"] : ["denied"]).contains(status) else {
            throw Issue("結果を確認できません。サーバーの記録を確認してください。")
        }
        return status == "pending" ? "ほかの承認待ち" : (allow ? "承認済み" : "拒否済み")
    }
}
