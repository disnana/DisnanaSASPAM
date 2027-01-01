import SwiftUI
import CryptoTokenKit
import UIKit

struct Record: Codable {
    let token: String
    let cert: String
}

@MainActor final class Lab: ObservableObject {
    static let registry = TKSmartCardTokenRegistrationManager.default
    private let watcher = TKTokenWatcher()
    private let store = UserDefaults.standard
    private let recordKey = "labRegistration1"
    private var record: Record? {
        get { store.data(forKey: recordKey).flatMap { try? JSONDecoder().decode(Record.self, from: $0) } }
        set {
            if let value = newValue { store.set(try? JSONEncoder().encode(value), forKey: recordKey) }
            else { store.removeObject(forKey: recordKey) }
        }
    }
    @Published var ready = false
    @Published var saved = false
    @Published var busy = ""
    @Published var message = ""
    @Published var failed = false
    @Published var verified = false
    @Published var entries = [String]()
    @Published var choices = [String]()
    @Published var selected = ""
    @Published var observation = ""
    private var stage = ""
    var pending: Bool { saved && record?.cert.isEmpty == true }
    private var hadBackground = false

    func log(_ text: String) {
        entries.append(text)
        if entries.count > 24 { entries.removeFirst() }
    }

    var report: String {
        (["PIV Lab 0.4 / iOS " + UIDevice.current.systemVersion] + entries +
            (observation.isEmpty ? [] : ["実機での確認　" + observation])).joined(separator: "\n")
    }

    func check() {
        guard busy.isEmpty else { return }
        ready = false
        failed = false
        verified = false
        observation = ""
        choices = []
        selected = ""
        entries = []
        saved = record != nil
        if let r = record, !Self.registry.registeredSmartCardTokens.contains(r.token) {
            record = nil
            saved = false
            log("以前の登録がiOSにありません")
        }
        if saved {
            log("このアプリで登録したカードあり")
            message = pending ? "iOSに登録済みです。証明書を確認してください。" : "カードを離し、署名テストへ進んでください。"
        } else {
            message = "ほかのカードを外し、登録を開始してください。"
        }
        guard let slot = TKSmartCardSlotManager.default else {
            log("01 スロット管理を取得できません")
            if !saved { failed = true; message = "この署名環境ではスロット管理を開始できません。" }
            return
        }
        ready = slot.isNFCSupported()
        log(ready ? "01 NFC利用可能" : "01 NFC利用不可")
        if !ready && !saved { failed = true; message = "NFCを利用できません。端末の状態を確認してください。" }
    }

    private func start(_ label: String) {
        failed = false
        verified = false
        observation = ""
        hadBackground = false
        stage = label
        busy = label
        message = ""
        log(label)
    }
    private func stop(_ error: Error) {
        failed = true
        if let problem = error as? Problem { message = stage + "　" + problem.message }
        else {
            let ns = error as NSError
            message = "\(stage) で停止（\(ns.domain) \(ns.code)）。PINが不明な場合は再試行しないでください。"
        }
        log("停止　" + message)
    }
    func background() {
        if !busy.isEmpty && !hadBackground { hadBackground = true; log("操作中にバックグラウンドへ移行") }
    }

    func enroll() async {
        guard !saved, ready, busy.isEmpty, let manager = TKSmartCardSlotManager.default else { return }
        let existing = Set(watcher.tokenIDs).union(Self.registry.registeredSmartCardTokens)
        start("02 NFC読み取り")
        defer { busy = "" }
        do {
            let session = try await manager.createNFCSlot(message: "YubiKeyをiPhoneの上部にかざしてください。")
            var ended = false
            defer { if !ended { session.end() } }
            stage = "03 カードの認識"
            for _ in 0..<32 {
                try Task.checkCancellation()
                let fresh = Set(watcher.tokenIDs).subtracting(existing)
                guard fresh.count <= 1 else { throw Problem("複数のカードを検出しました。登録を中止しました。") }
                if let token = fresh.first, !token.isEmpty {
                    guard !Self.registry.registeredSmartCardTokens.contains(token) else {
                        throw Problem("登録済みのカードです。上書きしません。")
                    }
                    stage = "04 iOSへの登録"
                    busy = stage
                    try Self.registry.registerSmartCard(tokenID: token, promptMessage: "PIV Lab のテスト署名用カードをかざしてください。")
                    record = Record(token: token, cert: "")
                    saved = true
                    log("04 iOS登録成功")
                    session.end()
                    ended = true
                    try await resolve(token)
                    return
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            throw Problem("新しいカードが見つかりません。既存の登録は変更していません。")
        } catch { stop(error) }
    }

    private func resolve(_ token: String) async throws {
        stage = "05 登録済み証明書の確認"
        busy = stage
        let ids = try await Task.detached(priority: .userInitiated) {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                let matches = try Candidate.find(token)
                if !matches.isEmpty { return Set(matches.map(\.id)).sorted() }
            }
            throw Problem("登録済みですが、iOSから証明書と鍵の組を取得できません。再登録は不要です。" + Candidate.diagnostic(token))
        }.value
        guard Self.registry.registeredSmartCardTokens.contains(token) else { throw Problem("登録が見つかりません。") }
        if ids.count > 1 && !ids.contains(selected) {
            choices = ids
            selected = ids[0]
            message = "署名に使う証明書を選択して確定してください。"
            return
        }
        let chosen = ids.count == 1 ? ids[0] : selected
        record = Record(token: token, cert: chosen)
        choices = []
        log("05 証明書を確認")
        message = "カードを離してから署名に進んでください。"
    }

    func sign() async {
        guard let r = record, busy.isEmpty else { return }
        start("06 登録鍵を確認中")
        defer { busy = "" }
        do {
            guard Self.registry.registeredSmartCardTokens.contains(r.token) else {
                throw Problem("iOSに登録がありません。環境を再確認してください。")
            }
            if r.cert.isEmpty { try await resolve(r.token); return }
            let candidate = try await Task.detached(priority: .userInitiated) {
                guard let candidate = try Candidate.find(r.token).first(where: { $0.id == r.cert }) else {
                    throw Problem("登録後の証明書をKeychainから取得できません。")
                }
                return candidate
            }.value
            log("06 登録証明書が一致")
            stage = "07 署名と検証"
            busy = "署名を待っています"
            let result = try await Task.detached(priority: .userInitiated) {
                try candidate.signTest(token: r.token)
            }.value
            verified = true
            log("07 " + result + " 署名・検証成功／変更データ拒否")
            message = "署名を検証しました。実際に表示された画面を記録してください。"
        } catch { stop(error) }
    }

    func forget() {
        guard let r = record, busy.isEmpty else { return }
        do {
            if Self.registry.registeredSmartCardTokens.contains(r.token) {
                try Self.registry.unregisterSmartCard(tokenID: r.token)
            }
            record = nil
            check()
            message = "テスト登録を解除しました。YubiKeyの内容は変更していません。"
        } catch { stage = "登録解除"; stop(error) }
    }
}
