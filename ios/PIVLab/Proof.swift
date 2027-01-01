import Foundation
import CryptoKit
import Security

struct Problem: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct Candidate: Identifiable {
    let id: String
    let identity: SecIdentity
    let publicKey: SecKey
    var short: String { String(id.prefix(12)) }

    init(_ identity: SecIdentity) throws {
        var cert: SecCertificate?
        let status = SecIdentityCopyCertificate(identity, &cert)
        guard status == errSecSuccess, let cert, let key = SecCertificateCopyKey(cert) else {
            throw Problem("公開鍵を取得できません（\(status)）")
        }
        self.identity = identity
        publicKey = key
        id = SHA256.hash(data: SecCertificateCopyData(cert) as Data)
            .map { String(format: "%02x", $0) }.joined()
    }

    static func find(_ token: String) throws -> [Candidate] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrAccessGroup as String: kSecAttrAccessGroupToken,
            kSecAttrTokenID as String: token,
            kSecMatchLimit as String: kSecMatchLimitAll,
            kSecReturnRef as String: true
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [SecIdentity] else {
            throw Problem("Keychainの証明書検索に失敗（OSStatus \(status)）")
        }
        return try items.map { try Candidate($0) }
    }

    func signTest(token: String) throws -> String {
        var key: SecKey?
        let status = SecIdentityCopyPrivateKey(identity, &key)
        guard status == errSecSuccess, let key else {
            throw Problem("秘密鍵の参照に失敗（OSStatus \(status)）")
        }
        let attrs = SecKeyCopyAttributes(key) as? [String: Any]
        guard attrs?[kSecAttrTokenID as String] as? String == token else {
            throw Problem("選択したカードの鍵と確認できません。署名は行いません。")
        }
        return try Self.prove(key: key, publicKey: publicKey)
    }

    static func prove(key: SecKey, publicKey: SecKey) throws -> String {
        let choices: [(SecKeyAlgorithm, String)] = [
            (.ecdsaSignatureMessageX962SHA256, "ECDSA / SHA-256"),
            (.rsaSignatureMessagePKCS1v15SHA256, "RSA / SHA-256")
        ]
        guard let (alg, name) = choices.first(where: {
            SecKeyIsAlgorithmSupported(key, .sign, $0.0) &&
            SecKeyIsAlgorithmSupported(publicKey, .verify, $0.0)
        }) else { throw Problem("この鍵は対応する署名方式を利用できません。") }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else {
            throw Problem("乱数を生成できません。")
        }
        var message = Data("Disnana PIV Lab / local diagnostic only / v1\u{0}".utf8)
        message.append(contentsOf: bytes)
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(key, alg, message as CFData, &error) else {
            if let error { throw error.takeRetainedValue() as Error }
            throw Problem("署名が返りませんでした。")
        }
        guard SecKeyVerifySignature(publicKey, alg, message as CFData, signature, nil) else {
            throw Problem("登録証明書で署名を検証できません。")
        }
        message.append(1)
        guard !SecKeyVerifySignature(publicKey, alg, message as CFData, signature, nil) else {
            throw Problem("異なるデータでも検証が成功しました。")
        }
        return name
    }
}
