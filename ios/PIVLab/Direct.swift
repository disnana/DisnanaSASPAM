import Foundation
import Security
import CryptoKit
import CryptoTokenKit
import YubiKit

// A single, caller-owned iOS NFC slot. Communication stops when its
// TKSmartCard session ends. Do not fall back to a different reader.
private final class NFCTransport: SmartCardConnection, @unchecked Sendable {
    let card: TKSmartCard
    init(card: TKSmartCard) { self.card = card }
    required init() async throws(SmartCardConnectionError) { throw .unsupported }
    static func makeConnection() async throws(SmartCardConnectionError) -> Self { throw .unsupported }
    func close(error: Error?) async {}
    func waitUntilClosed() async -> Error? { SmartCardConnectionError.unsupported }
    func send(data: Data) async throws(SmartCardConnectionError) -> Data {
        do { return try await card.transmit(data) }
        catch { throw .connectionLost }
    }
}

struct DirectProof {
    let fingerprint: Data
    let remaining: Int
    var short: String { fingerprint.prefix(6).map { String(format: "%02x", $0) }.joined() }

    static func run(previous: DirectProof? = nil, pin: String? = nil) async throws -> DirectProof {
        guard let manager = TKSmartCardSlotManager.default else { throw Problem("NFCを利用できません。") }
        let nfc = try await manager.createNFCSlot(message: "YubiKeyをiPhoneの上部にかざしたままにしてください。")
        defer { nfc.end() }
        guard let name = nfc.slotName, let slot = manager.slotNamed(name),
              let card = slot.makeSmartCard() else { throw Problem("NFCスロットを開けません。") }
        guard try await card.beginSession() else { throw Problem("カードとの通信を開始できません。") }
        defer { card.endSession() }
        let piv: PIVSession
        do { piv = try await PIVSession.makeSession(connection: NFCTransport(card: card), scpKeyParams: nil, isFIPSKey: nil) }
        catch { throw Problem("PIVアプリを選択できません。カードを離さずにお試しください。") }
        let der: Data
        do { der = try await piv.getCertificate(in: .authentication).der }
        catch { throw Problem("NFCで9aの証明書を取得できません。PINは送っていません。") }
        guard let cert = SecCertificateCreateWithData(nil, der as CFData),
              let key = SecCertificateCopyKey(cert),
              let attrs = SecKeyCopyAttributes(key) as? [String: Any],
              attrs[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attrs[kSecAttrKeySizeInBits as String] as? Int == 256 else {
            throw Problem("9aにECC P-256の証明書が必要です。PINは送っていません。")
        }
        let digest = Data(SHA256.hash(data: der))
        let left: Int
        do { left = try await piv.getPinAttempts() }
        catch { throw Problem("9aは読めましたがPINの残り回数が不明です。PINは送っていません。") }
        let result = DirectProof(fingerprint: digest, remaining: left)
        guard let pin else { return result }
        guard let previous, previous.fingerprint == digest else {
            throw Problem("最初の証明書と一致しません。PINは送っていません。")
        }
        guard left >= 2 else { throw Problem("残り試行回数が2回未満です。PINは送っていません。") }
        guard (6...8).contains(pin.utf8.count), pin.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) else {
            throw Problem("この検証は6〜8桁の数字のPIV PINに対応します。")
        }
        var challenge = Data("Disnana PIV Lab / NFC / local only / v1\u{0}".utf8)
        var nonce = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &nonce) == errSecSuccess else { throw Problem("乱数生成に失敗") }
        challenge.append(contentsOf: nonce)
        try Task.checkCancellation()
        let auth: PIV.VerifyPinResult
        do { auth = try await piv.verifyPin(pin) }
        catch { throw Problem("PINの確認結果が不明です。再入力せず、残り回数を確認してください。") }
        switch auth {
        case .success: break
        case .fail(let count): throw Problem("PIV PINが一致しません。残り\(count)回です。再試行を中止してください。")
        case .pinLocked: throw Problem("PIV PINがロックされています。")
        @unknown default: throw Problem("PINを確認できません。")
        }
        let signature: Data
        do {
            signature = try await piv.sign(challenge, in: .authentication, keyType: .ec(.secp256r1), using: .hash(.sha256))
        } catch { throw Problem("PIN確認後、9aでの署名に失敗しました。") }
        guard SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256, challenge as CFData, signature as CFData, nil),
              !SecKeyVerifySignature(key, .ecdsaSignatureMessageX962SHA256, (challenge + Data([1])) as CFData, signature as CFData, nil)
        else { throw Problem("9aの公開鍵で署名を検証できません。") }
        return result
    }
}
