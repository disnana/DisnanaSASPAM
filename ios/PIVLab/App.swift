import SwiftUI

@main struct PIVLabApp: App {
    var body: some Scene {
        WindowGroup { LabView() }
    }
}

struct LabView: View {
    @StateObject private var lab = Lab()
    @Environment(\.scenePhase) private var phase
    @State private var remove = false
    @State private var copied = false
    @State private var initialized = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 14) {
                        Image(systemName: lab.failed ? "exclamationmark.circle" :
                              lab.verified ? "checkmark.seal.fill" : "wave.3.right.circle.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(lab.failed ? Color.orange : Color.accentColor)
                            .accessibilityHidden(true)
                        Text(lab.verified ? "署名を確認しました" : lab.saved ? "PIV署名テスト" : "YubiKeyを登録")
                            .font(.title2.bold())
                        if lab.busy.isEmpty {
                            Text(lab.message).foregroundStyle(.secondary)
                        } else { ProgressView(lab.busy) }
                    }
                    .frame(maxWidth: .infinity).multilineTextAlignment(.center)
                    .padding(.vertical, 10).listRowBackground(Color.clear)
                }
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
                        Label(lab.pending ? (lab.choices.isEmpty ? "証明書を確認" : "証明書を確定") : lab.saved ? "テストデータに署名" : "NFCで読み取り、登録",
                              systemImage: lab.saved ? "signature" : "wave.3.right")
                            .font(.headline).frame(maxWidth: .infinity, minHeight: 40)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!lab.busy.isEmpty || (!lab.saved && !lab.ready))
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                } footer: {
                    Text(lab.saved ?
                         "PINはiOSの案内でのみ入力してください。PINが不明ならキャンセルしてください。連続で間違えるとカードがロックされます。" :
                         "iOS標準のスマートカード機能を使います。iOSに登録が残ります。カードの書き換えやSSH接続は行いません。")
                }
                if lab.verified {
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
                if lab.saved {
                    Section {
                        Button("このテスト登録を解除", role: .destructive) { remove = true }
                            .disabled(!lab.busy.isEmpty)
                    }
                }
            }
            .navigationTitle("PIV Lab")
            .toolbar {
                Button("環境を再確認", systemImage: "arrow.clockwise") {
                    lab.check()
                    copied = false
                }.disabled(!lab.busy.isEmpty)
            }
            .onAppear { if !initialized { initialized = true; lab.check() } }
            .onChange(of: phase) { _, next in if next == .background { lab.background() } }
            .confirmationDialog("このアプリで追加したiOSの登録を解除します。カード内の鍵は残ります。",
                                isPresented: $remove, titleVisibility: .visible) {
                Button("登録を解除", role: .destructive) { lab.forget(); copied = false }
            }
        }
    }
}
