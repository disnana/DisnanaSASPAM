import SwiftUI

@main struct PIVLabApp: App {
    var body: some Scene {
        WindowGroup { LabView() }
    }
}

struct LabView: View {
    @StateObject private var lab = Lab()
    @Environment(\.scenePhase) private var phase
    @State private var pin = ""
    @FocusState private var focused: Bool
    @State private var remove = false
    @State private var copied = false
    @State private var initialized = false

    var body: some View {
        NavigationStack {
            List {
                Picker("検証方式", selection: $lab.direct) {
                    Text("9a直接").tag(true)
                    Text("iOS標準").tag(false)
                }
                .pickerStyle(.segmented).disabled(!lab.busy.isEmpty)
                .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                .onChange(of: lab.direct) { _, _ in pin = ""; copied = false; lab.check() }
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: lab.failed ? "exclamationmark.circle" :
                              lab.verified ? "checkmark.seal.fill" : "wave.3.right.circle.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(lab.failed ? Color.orange : Color.accentColor)
                            .accessibilityHidden(true)
                        Text(lab.verified ? "署名を確認しました" : lab.direct ? (lab.proof == nil ? "9aを読み取る" : "9aで署名") : lab.saved ? "PIV署名テスト" : "YubiKeyを登録")
                            .font(.title2.bold())
                        if lab.busy.isEmpty {
                            Text(lab.message).foregroundStyle(.secondary)
                        } else { ProgressView(lab.busy) }
                    }
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    .padding(.vertical, 10).listRowBackground(Color.clear)
                }
                if lab.direct {
                    if let proof = lab.proof {
                        Section("読み取った証明書") {
                            LabeledContent("SHA-256 先頭", value: proof.short)
                            if !lab.verified && proof.remaining >= 2 {
                                SecureField("PIV PIN（数字6〜8桁）", text: $pin)
                                    .keyboardType(.numberPad).focused($focused)
                                    .privacySensitive().disabled(!lab.busy.isEmpty)
                            }
                        } footer: {
                            if !lab.verified {
                                Text("読取時点で残り" + String(proof.remaining) + "回。PIV PINはアプリ内で入力し、証明書が一致したカードにNFCで1回だけ渡します。不明な場合は入力しないでください。")
                            }
                        }
                    }
                    Section {
                        Button {
                            focused = false
                            copied = false
                            let input = lab.proof == nil ? nil : pin
                            pin = ""
                            if lab.verified { lab.check(); return }
                            Task { await lab.readDirect(pin: input) }
                        } label: {
                            Label(lab.verified ? "別のテストを開始" : lab.proof == nil ? "NFCで証明書を読む" : "同じカードで署名",
                                  systemImage: lab.proof == nil ? "wave.3.right" : "signature")
                                .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!lab.ready || !lab.busy.isEmpty || (!lab.verified && lab.proof != nil &&
                            ((lab.proof?.remaining ?? 0) < 2 || !(6...8).contains(pin.utf8.count) || !pin.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }))))
                        .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                    } footer: {
                        Text("YubiKey 5 NFC・9a・ECC P-256 用。自分の検証用カードだけを使用してください。iOS登録やカードの書き換えは行いません。")
                    }
                } else {
                Section {
                    if !lab.choices.isEmpty {
                        Picker("証明書のSHA-256先頭", selection: $lab.selected) {
                            ForEach(lab.choices, id: \.self) { item in
                                Text(String(item.prefix(12))).monospaced().tag(item)
                            }
                        }
                    }
                    Button {
                        copied = false
                        Task { if lab.saved { await lab.sign() } else { await lab.enroll() } }
                    } label: {
                        Label(lab.saved ? "テストデータに署名" : "NFCで読み取り、登録",
                              systemImage: lab.saved ? "signature" : "wave.3.right")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!lab.busy.isEmpty || (!lab.saved && !lab.ready))
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                } footer: {
                    Text(lab.saved ?
                         "USB機器を外し、iOSの案内で再度タッチしてください。PINが不明ならキャンセルしてください。連続で間違えるとカードがロックされます。" :
                         "PIV鍵と証明書を設定済みのテスト用カードを使用してください。iOSに登録が残ります。カードの書き換えやSSH接続は行いません。")
                }
                }
                if lab.verified && !lab.direct {
                    Section("署名時の動作を記録") {
                        ForEach(["iOSのNFC画面で再タッチ", "別アプリへ移動", "再タッチなし・その他"], id: \.self) { item in
                            Button {
                                lab.observation = item
                                copied = false
                            } label: {
                                HStack {
                                    Text(item).foregroundStyle(.primary)
                                    Spacer()
                                    if lab.observation == item { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                }
                Section {
                    ForEach(Array(lab.entries.indices), id: \.self) { n in
                        Text(lab.entries[n]).font(.subheadline).textSelection(.enabled)
                    }
                    Button {
                        UIPasteboard.general.setItems([["public.utf8-plain-text": lab.report]],
                            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
                        copied = true
                    } label: {
                        Label(copied ? "コピー済み" : "診断結果をコピー", systemImage: "doc.on.doc")
                    }
                } header: { Text("端末内の診断") }
                  footer: { Text("PIN・鍵・カードID・署名は診断結果に含めません。外部送信はありません。") }
                if lab.saved && !lab.direct {
                    Section {
                        Button("このテスト登録を解除", role: .destructive) { remove = true }
                            .disabled(!lab.busy.isEmpty)
                    }
                }
            }
            .navigationTitle("PIV Lab")
            .toolbar {
                Button("環境を再確認", systemImage: "arrow.clockwise") {
                    pin = ""
                    lab.check()
                    copied = false
                }.disabled(!lab.busy.isEmpty)
            }
            .onAppear { if !initialized { initialized = true; lab.check() } }
            .onChange(of: phase) { _, next in if next != .active { pin = "" }; if next == .background { lab.background() } }
            .confirmationDialog("このアプリで追加したiOSの登録を解除します。カード内の鍵は残ります。",
                                isPresented: $remove, titleVisibility: .visible) {
                Button("登録を解除", role: .destructive) { lab.forget(); copied = false }
            }
        }
    }
}
