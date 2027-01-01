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
    @Published var direct = true
    @Published var proof: DirectProof?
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
        (["PIV Lab 0.3 / iOS " + UIDevice.current.systemVersion] + entries +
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
        proof = nil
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
        if direct {
            log("方式　9a直接")
            message = "最初に9aの証明書を読み取ります。PIN入力は不要です。"
        } else { log("方式　iOS標準") }
        guard let slot = TKSmartCardSlotManager.default else {
            log("01 スロット管理を取得できません")
            if direct || !saved { failed = true; message = "この署名環境ではスロット管理を開始できません。" }
            return
        }
        ready = slot.isNFCSupported()
        log(ready ? "01 NFC利用可能" : "01 NFC利用不可")
        if !ready && (direct || !saved) { failed = true; message = "NFCを利用できません。端末の状態を確認してください。" }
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

    func readDirect(pin: String? = nil) async {
        guard busy.isEmpty, ready, direct else { return }
        let previous = proof
        guard (pin == nil) == (previous == nil) else { return }
        start(pin == nil ? "02 NFCで9aを確認中" : "03 証明書の照合と署名")
        defer { busy = "" }
        do {
            let result = try await DirectProof.run(previous: previous, pin: pin)
            proof = result
            if pin == nil {
                log("02 9a証明書を取得・ECC P-256")
                if result.remaining < 2 {
                    failed = true
                    message = "PINの残り回数が2回未満です。署名は行いません。"
                } else {
                    message = "カードを一度離し、同じカードで署名を試してください。"
                }
            } else {
                verified = true
                log("03 9a直接署名を検証・改変データ拒否")
                message = "署名を検証しました。iOS標準の登録は別のテストです。"
            }
        } catch {
            if pin != nil { proof = nil }
            stop(error)
        }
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
            var ended = false
            defer { if !ended { session.end() } }
            log("02 NFCセッション開始")
            stage = "03 カードの認識"
            var detected: String?
            var found = [Candidate]()
            for _ in 0..<24 {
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
                guard repeatToken == nil, watcher.tokenIDs.contains(token),
                      !Self.registry.registeredSmartCardTokens.contains(token) else {
                    throw Problem("カードを再確認できないため登録を中止しました。")
                }
                stage = "05 iOSへの登録"
                try Self.registry.registerSmartCard(tokenID: token, promptMessage: "PIV Lab のテスト署名に使うYubiKeyをかざしてください。")
                record = Record(token: token, cert: "")
                saved = true
                log("05 iOS登録成功・証明書未確認")
                session.end()
                ended = true
                stage = "06 登録後の検索"
                for _ in 0..<8 {
                    try await Task.sleep(for: .milliseconds(300))
                    found = try Candidate.find(token)
                    if !found.isEmpty { break }
                }
                guard !found.isEmpty else {
                    log(Candidate.diagnostic(token))
                    throw Problem("iOS登録後も鍵が見えません。テスト登録を解除して「9a直接」を選べます。")
                }
                let choicesAfter = Set(found.map(\.id)).sorted()
                guard choicesAfter.count == 1 else {
                    throw Problem("登録後に複数の証明書を検出。誤選択防止のため「9a直接」で確認してください。")
                }
                record = Record(token: token, cert: choicesAfter[0])
                log("06 登録後に証明書を検出")
                message = "カードを離してからテストデータに署名してください。"
                return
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
                let items = try Candidate.find(r.token)
                guard let candidate = items.first(where: { $0.id == r.cert || (r.cert.isEmpty && items.count == 1) }) else {
                    throw Problem("登録後の証明書をKeychainから取得できません。")
                }
                return candidate
            }.value
            if r.cert.isEmpty {
                record = Record(token: r.token, cert: candidate.id)
                message = "証明書を検出しました。もう一度署名を選んでください。"
                log("06 証明書を検出")
                return
            }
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
