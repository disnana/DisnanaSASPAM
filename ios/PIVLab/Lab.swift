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
    private var seenToken: String?
    private var hadBackground = false

    func log(_ text: String) {
        entries.append(text)
        if entries.count > 24 { entries.removeFirst() }
    }

    var report: String {
        (["PIV Lab 0.2 / iOS " + UIDevice.current.systemVersion] + entries +
            (observation.isEmpty ? [] : ["実機での確認　" + observation])).joined(separator: "\n")
    }

    func check() {
        guard busy.isEmpty else { return }
        ready = false
        failed = false
        verified = false
        observation = ""
        choices = []
        seenToken = nil
        entries = []
        saved = record != nil
        if let r = record, !Self.registry.registeredSmartCardTokens.contains(r.token) {
            record = nil
            saved = false
            log("以前の登録がiOSにありません")
        }
        if saved {
            log("このアプリで登録したカードあり")
            message = "カードを離し、署名テストへ進んでください。"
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
        let repeatToken = seenToken
        let target = selected
        choices = []
        start("02 NFC読み取り")
        defer { busy = "" }
        do {
            let session = try await manager.createNFCSlot(message: "YubiKeyをiPhoneの上部にかざしたままにしてください。")
            defer { session.end() }
            log("02 NFCセッション開始")
            stage = "03 カードの認識"
            var detected: String?
            var found = [Candidate]()
            for _ in 0..<40 {
                try Task.checkCancellation()
                let fresh = Set(watcher.tokenIDs).subtracting(existing)
                guard fresh.count <= 1 else { throw Problem("複数のカードを検出しました。1枚だけで試してください。") }
                if let token = fresh.first {
                    if let prior = detected, prior != token { throw Problem("読み取り中にカードが変わりました。") }
                    if detected == nil {
                        log("03 新規トークン検出")
                        stage = "04 証明書検索"
                        busy = stage
                    }
                    detected = token
                    found = try Candidate.find(token)
                    if !found.isEmpty { break }
                }
                try await Task.sleep(for: .milliseconds(250))
            }
            guard let token = detected else {
                throw Problem("新しいカードを検出できません。既存の登録は上書きしません。")
            }
            guard !found.isEmpty else {
                log(Candidate.diagnostic(token))
                throw Problem("カードは認識しましたが、利用可能なPIV証明書と鍵が見つかりません。")
            }
            let ids = Set(found.map(\.id)).sorted()
            log("04 証明書 \(ids.count) 件")
            if ids.count > 1 && (repeatToken != token || !ids.contains(target)) {
                choices = ids
                seenToken = token
                selected = ids[0]
                message = "証明書を選択し、カードを一度離してから再度かざしてください。"
                return
            }
            if let previous = repeatToken, previous != token { throw Problem("先ほどと同じカードを使ってください。") }
            let picked = ids.count == 1 ? ids[0] : target
            guard !Self.registry.registeredSmartCardTokens.contains(token) else {
                throw Problem("すでに登録済みのため中止しました。")
            }
            stage = "05 iOSへの登録"
            try Self.registry.registerSmartCard(tokenID: token, promptMessage: "PIV Lab のテスト署名に使うYubiKeyをかざしてください。")
            record = Record(token: token, cert: picked)
            saved = true
            log("05 iOS登録成功")
            message = "カードを離してください。署名テストで再びかざします。"
        } catch { stop(error) }
    }

    func sign() async {
        guard let r = record, busy.isEmpty else { return }
        start("06 登録鍵を確認中")
        defer { busy = "" }
        do {
            guard Self.registry.registeredSmartCardTokens.contains(r.token) else {
                throw Problem("iOSに登録がありません。環境を再確認してください。")
            }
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
