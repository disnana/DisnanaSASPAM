import SwiftUI
import VisionKit
import AVFoundation

@main struct DisnanaApprovalApp: App {
    var body: some Scene { WindowGroup { Home() } }
}

private struct Item: Identifiable, Hashable {
    let pair: Enrollment
    let request: SSHRequest
    var id: String { pair.id + "/" + request.id }
}

private struct Event: Identifiable, Codable {
    let id: UUID
    let date: Date
    let host, result: String

    var appearance: (symbol: String, color: Color) {
        switch result {
        case "承認済み": return ("checkmark.circle.fill", .green)
        case "拒否済み": return ("xmark.circle.fill", .red)
        case "期限切れ": return ("clock.badge.xmark", .secondary)
        case "ほかの承認待ち": return ("hourglass", .orange)
        default: return ("info.circle", .secondary)
        }
    }
}

@MainActor private final class Inbox: ObservableObject {
    @Published var servers = [Enrollment]()
    @Published var items = [Item]()
    @Published var failures = [String:String]()
    @Published var history = [Event]()
    @Published var error: String?
    @Published var receipt: Event?
    @Published var busy = false
    @Published var syncing = false
    @Published var last: Date?
    @Published var path = [Item]()
    @Published var tab = 0
    @Published var pairing = false
    var sceneActive = false
    var backgroundGeneration = 0
    private var revision = 0
    private var target: ApprovalLink?
    var hasTarget: Bool { target != nil }
    private let file = URL.applicationSupportDirectory.appending(path:"ssh-events.json")

    init() {
        do { servers = try KeyStore.load() } catch { self.error = error.localizedDescription }
        if let data = try? Data(contentsOf:file) {
            history = (try? JSONDecoder().decode([Event].self,from:data)) ?? []
        }
    }

    func record(_ event: Event?) {
        if let event { history = Array(([event] + history).prefix(100)) } else { history = [] }
        do {
            try FileManager.default.createDirectory(at:file.deletingLastPathComponent(), withIntermediateDirectories:true)
            try JSONEncoder().encode(history).write(to:file,options:[.atomic,.completeFileProtection])
            var url = file
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try url.setResourceValues(values)
        } catch { self.error = "端末の履歴を保存できませんでした。" }
    }

    func open(_ url: URL) {
        guard !busy, let link = ApprovalLink(url) else { return }
        target = link
        pairing = false
        tab = 0
        path = []
        if sceneActive { Task { await refresh() } }
    }

    func refresh() async {
        guard sceneActive, !busy, !syncing, !Task.isCancelled else { return }
        syncing = true
        defer { syncing = false }
        let gen = revision
        var rows = [Item]()
        var errors = [String:String]()
        await withTaskGroup(of:(Enrollment,[SSHRequest],String?).self) { group in
            for pair in servers {
                group.addTask {
                    do { return (pair, try await pair.pending(), nil) }
                    catch { return (pair, [], error.localizedDescription) }
                }
            }
            for await (pair, requests, failure) in group {
                errors[pair.id] = failure
                rows += requests.map { Item(pair:pair,request:$0) }
            }
        }
        guard gen == revision, !busy, sceneActive else { return }
        items = rows.sorted { $0.request.deadline < $1.request.deadline }
        failures = errors
        last = Date()
        if let link = target {
            target = nil
            if let index = link.uniqueIndex(in:items.map({$0.request.id})) { path = [items[index]] }
            else if case .request = link { error = "該当する承認要求を特定できません。接続状態と期限を確認してください。" }
        }
    }
    func remove(_ pair: Enrollment) {
        guard !busy else { return }
        do {
            try KeyStore.forget(pair)
            revision += 1
            servers.removeAll { $0 == pair }
            items.removeAll { $0.pair == pair }
            failures[pair.id] = nil
        } catch { self.error = error.localizedDescription }
    }

    func decide(_ item: Item, allow: Bool) async {
        guard !busy, items.contains(item), path.last == item else { return }
        busy = true
        revision += 1
        defer { busy = false }
        do {
            let generation = backgroundGeneration
            let status = try await item.pair.decide(item.request,allow:allow) { elapsed in
                DecisionGate.check(remaining:item.request.deadline.timeIntervalSinceNow,
                    interrupted:self.backgroundGeneration != generation || UIApplication.shared.applicationState == .background,
                    current:self.tab == 0 && self.path.last == item && self.items.contains(item) && !self.pairing,
                    active:self.sceneActive && UIApplication.shared.applicationState == .active,
                    elapsed:elapsed)
            }
            let event = Event(id:UUID(),date:Date(),host:item.request.user+"@"+item.request.serverName,result:status)
            record(event)
            receipt = event
            Task {
                try? await Task.sleep(for:.seconds(4))
                if receipt?.id == event.id { receipt = nil }
            }
            items.removeAll { $0.id == item.id }
            path = []
        } catch let expired as DecisionExpired {
            record(Event(id:UUID(), date:Date(), host:item.request.user+"@"+item.request.serverName,
                         result:"期限切れ"))
            items.removeAll { $0.id == item.id }
            path = []
            self.error = expired.localizedDescription
        } catch { self.error = error.localizedDescription }
    }
}

private struct Home: View {
    @StateObject private var box = Inbox()
    @Environment(\.scenePhase) private var phase
    @State private var clear = false
    @AppStorage("foregroundPolling") private var polling = false
    var body: some View {
        TabView(selection:$box.tab) {
            NavigationStack(path:$box.path) {
                inbox.navigationDestination(for:Item.self) { item in Review(box:box,item:item) }
            }.tabItem { Label("承認",systemImage:"tray") }.badge(box.items.count).tag(0)
            NavigationStack {
                List {
                    if box.servers.isEmpty { ContentUnavailableView("サーバー未登録",systemImage:"server.rack",description:Text("右上の＋から登録できます。")) }
                    ForEach(box.servers) { pair in
                        NavigationLink {
                            ServerInfo(box:box,pair:pair)
                        } label: {
                            Label {
                                Text(pair.server.name).font(.headline)
                                Text(pair.origin).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                if let note = box.failures[pair.id] { Text(note).font(.footnote).foregroundStyle(.orange) }
                            } icon: { Image(systemName:"server.rack") }
                        }
                    }
                }.navigationTitle("サーバー").toolbar {
                    Button("サーバーを追加",systemImage:"plus") { box.pairing = true }
                }.refreshable { await box.refresh() }
            }.tabItem { Label("サーバー",systemImage:"server.rack") }.tag(1)
            NavigationStack {
                List(box.history) { event in
                    HStack(alignment:.top, spacing:12) {
                        Image(systemName:event.appearance.symbol)
                            .font(.title3).foregroundStyle(event.appearance.color)
                            .accessibilityHidden(true)
                        VStack(alignment:.leading,spacing:4) {
                            Text(event.host).font(.headline)
                            Text(event.result).font(.subheadline.weight(.medium))
                            Text(event.date.formatted()).font(.caption).foregroundStyle(.secondary)
                        }
                    }.accessibilityElement(children:.combine)
                }.overlay { if box.history.isEmpty { ContentUnavailableView("履歴はありません",systemImage:"clock") } }
                .navigationTitle("履歴").toolbar {
                    Button("消去",role:.destructive) { clear = true }.disabled(box.history.isEmpty)
                }.confirmationDialog("この端末の履歴を消去しますか？",isPresented:$clear) {
                    Button("消去",role:.destructive) { box.record(nil) }
                }
            }.tabItem { Label("履歴",systemImage:"clock") }.tag(2)
            NavigationStack {
                Form {
                    Section("セキュリティ") {
                        LabeledContent("本人確認",value:"毎回 Face ID")
                        LabeledContent("端末鍵",value:"Secure Enclave")
                        LabeledContent("接続",value:"Tailscale · TLS 1.3")
                    }
                    Section {
                        Toggle("使用中に自動確認", isOn:$polling)
                    } footer: {
                        Text("オンにすると、アプリを開いたときに確認し、使用中は10秒ごとに更新します。自動確認がオフでも、右上の更新ボタンや下へのスワイプで確認できます。")
                        Text("バックグラウンド通知はサーバーの sudo saspam で Bark または ntfy を設定してください。")
                    }
                    Section { LabeledContent("SSH承認",value:"0.6.2") } footer: {
                        Text("履歴はこのiPhoneに最新100件まで保存します。Face IDの登録を変更した場合は端末の再登録が必要です。")
                    }
                }.navigationTitle("設定")
            }.tabItem { Label("設定",systemImage:"gearshape") }.tag(3)
        }
        .safeAreaInset(edge:.top) {
            if let event = box.receipt {
                Label {
                    Text(event.host + " · " + event.result)
                } icon: {
                    Image(systemName:event.appearance.symbol).foregroundStyle(event.appearance.color)
                }
                    .font(.subheadline.weight(.medium)).padding().background(.regularMaterial,in:Capsule())
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .disabled(box.busy)
        .sheet(isPresented:$box.pairing) { Pairing(box:box) }
        .onOpenURL { box.open($0) }
        .onChange(of:phase, initial:true) { _, next in
            box.sceneActive = next == .active
            if next == .background { box.backgroundGeneration += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for:UIApplication.didEnterBackgroundNotification)) { _ in
            box.backgroundGeneration += 1
        }
        .task(id:phase == .active ? (polling ? 2 : 1) : 0) {
            guard phase == .active else { return }
            box.sceneActive = true
            if box.hasTarget || (polling && !box.pairing) { await box.refresh() }
            while polling && !Task.isCancelled {
                do { try await Task.sleep(for:.seconds(10)) } catch { return }
                guard box.sceneActive else { return }
                if !box.pairing { await box.refresh() }
            }
        }
        .alert("SSH承認",isPresented:Binding(get:{box.error != nil},set:{ if !$0 {box.error=nil} })) {
            Button("閉じる") { box.error = nil }
        } message: { Text(box.error ?? "") }
        .modifier(PrivacyCover())
    }

    private var inbox: some View {
        List {
            if !box.failures.isEmpty {
                Button { box.tab = 1 } label: { Label("未確認のサーバー \(box.failures.count)台",systemImage:"exclamationmark.triangle") }
            }
            if !box.items.isEmpty {
                Section("期限が近い順") {
                    ForEach(box.items) { item in
                        NavigationLink(value:item) {
                            VStack(alignment:.leading,spacing:7) {
                                Text(item.pair.server.name).font(.subheadline).foregroundStyle(.secondary)
                                Text(item.request.user+"@"+item.request.serverName).font(.title3.bold())
                                HStack {
                                    Text(item.request.remoteHost).monospacedDigit()
                                    Spacer()
                                    Countdown(end:item.request.deadline)
                                }.font(.subheadline).foregroundStyle(.secondary)
                            }.padding(.vertical,5)
                        }
                    }
                }
            }
        }.overlay {
            if box.items.isEmpty && box.failures.isEmpty {
                if box.servers.isEmpty {
                    ContentUnavailableView {
                        Label("SSH承認を始める",systemImage:"terminal")
                    } description: { Text("サーバーで sudo saspam を開き、\niPhone連携のQRを発行してください。") }
                    actions: { Button("サーバーを追加") { box.pairing = true }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule) }
                } else if box.syncing {
                    ProgressView("確認中")
                } else if let time = box.last {
                    ContentUnavailableView("承認待ちはありません",systemImage:"tray",description:Text("最終確認 " + time.formatted(date:.omitted,time:.standard)))
                } else {
                    ContentUnavailableView("承認待ちを確認",systemImage:"tray",
                        description:Text("右上の更新ボタンを押すか、一覧を下に引いてください。"))
                }
            }
        }.navigationTitle("SSH承認").refreshable { await box.refresh() }
        .toolbar {
            Button("更新",systemImage:"arrow.clockwise") { Task { await box.refresh() } }.disabled(box.syncing)
        }
    }
}

private struct Countdown: View {
    let end: Date
    var body: some View {
        TimelineView(.periodic(from:.now,by:1)) { context in
            let seconds = Int(ceil(end.timeIntervalSince(context.date)))
            Text(seconds > 0 ? "残り \(seconds)秒" : "期限切れ").monospacedDigit()
        }
    }
}

private struct Review: View {
    @ObservedObject var box: Inbox
    let item: Item
    var body: some View {
        let r = item.request
        List {
            Section {
                VStack(spacing:10) {
                    Image(systemName:"terminal.fill").font(.system(size:42)).foregroundStyle(.tint)
                    Text(r.user + "@" + r.serverName).font(.title2.bold()).textSelection(.enabled)
                    Countdown(end:r.deadline).foregroundStyle(.secondary)
                }.multilineTextAlignment(.center).frame(maxWidth:.infinity).padding(.vertical).listRowBackground(Color.clear)
            }
            Section {
                LabeledContent("接続元IP",value:r.remoteHost)
                LabeledContent("ログイン先",value:r.serverName)
                LabeledContent("ユーザー",value:r.user)
                LabeledContent("承認サーバー",value:item.pair.server.name)
                LabeledContent("Tailscale",value:item.pair.origin)
            }.textSelection(.enabled)
            Section {
                TimelineView(.periodic(from:.now,by:1)) { tick in
                    VStack(spacing:12) {
                        if box.busy { ProgressView("本人確認中") }
                        else if tick.date >= r.deadline || !box.items.contains(item) { Text("この要求は現在承認できません。") }
                        else {
                            Button { Task { await box.decide(item,allow:true) } } label: {
                                HStack(spacing:8) {
                                    Image(systemName:"faceid").accessibilityHidden(true)
                                    Text("Face IDで承認").multilineTextAlignment(.center)
                                    Image(systemName:"faceid").hidden().accessibilityHidden(true)
                                }.font(.headline).frame(maxWidth:.infinity,minHeight:40)
                            }.buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                            Button("接続を拒否",role:.destructive) { Task { await box.decide(item,allow:false) } }
                                .buttonStyle(.borderless).frame(minHeight:44)
                        }
                    }.frame(maxWidth:.infinity)
                }
            }.listRowBackground(Color.clear)
        }.navigationTitle("接続の確認").navigationBarTitleDisplayMode(.inline)
    }
}

private struct Identity: View {
    let pair: Enrollment
    var body: some View {
        Section("登録ID") { Text(pair.id) }
        Section("照合コード") { Text(pair.fingerprint) }
    }
}

private struct ServerInfo: View {
    @ObservedObject var box: Inbox
    let pair: Enrollment
    @Environment(\.dismiss) private var dismiss
    @State private var confirm = false
    var body: some View {
        List {
            LabeledContent("Tailscale",value:pair.origin)
            Identity(pair:pair).font(.body.monospaced()).textSelection(.enabled)
            Section {
                Button("このiPhoneから削除",role:.destructive) { confirm = true }
            } footer: { Text("紛失時や端末の交換時はサーバー側でも登録を失効させてください。") }
        }.navigationTitle(pair.server.name)
        .confirmationDialog("この端末の鍵を削除しますか？ 再登録が必要です。",isPresented:$confirm) {
            Button("削除",role:.destructive) { box.remove(pair); dismiss() }
        }
    }
}

private struct Pairing: View {
    @ObservedObject var box: Inbox
    @Environment(\.dismiss) private var dismiss
    @State private var scanning = false
    @State private var invite: Invitation?
    @State private var registered: Enrollment?
    @State private var note = ""
    private func read(_ text: String?) {
        scanning = false
        do { invite = try Invitation.parse(text ?? ""); note = "" }
        catch { invite = nil; note = error.localizedDescription }
    }
    var body: some View {
        NavigationStack {
            List {
                if let pair = registered {
                    Section { Text("サーバーでEnterを押し、登録IDと照合コードが全桁一致したら yes と入力してください。") }
                    Identity(pair:pair).font(.body.monospaced()).textSelection(.enabled)
                } else if let i = invite {
                    Section("登録先") {
                        LabeledContent("サーバー",value:i.name)
                        LabeledContent("Tailscale",value:i.origin)
                        Text("証明書 SHA-256").font(.caption).foregroundStyle(.secondary)
                        Text(i.pin).font(.footnote.monospaced())
                    }
                    if box.busy { ProgressView("登録中").frame(maxWidth:.infinity) }
                    else {
                        Button("Face IDで登録",systemImage:"faceid") {
                            box.busy = true
                            Task {
                                defer { box.busy = false }
                                do {
                                    let p = try await Enrollment.register(i)
                                    box.last = nil
                                    box.servers.append(p)
                                    registered = p
                                    invite = nil
                                    note = ""
                                } catch { note = error.localizedDescription }
                            }
                        }
                        Button("読み取り直す") { invite = nil; note = "" }
                    }
                } else {
                    Section {
                        Button("QRコードを読み取る",systemImage:"qrcode.viewfinder") {
                            Task {
                                guard DataScannerViewController.isSupported, await AVCaptureDevice.requestAccess(for:.video),
                                      DataScannerViewController.isAvailable else { note = "カメラを利用できません。設定を確認するか招待JSONを貼り付けてください。"; return }
                                scanning = true
                            }
                        }
                        Button("招待JSONを貼り付け",systemImage:"doc.on.clipboard") { read(UIPasteboard.general.string) }
                    } footer: { Text("自分で管理するサーバーのコンソールから発行した招待だけを使用してください。") }
                }
                if !note.isEmpty { Text(note).foregroundStyle(.orange) }
            }.navigationTitle(registered == nil ? "サーバーを追加" : "登録の確認")
            .toolbar { Button(registered == nil ? "閉じる" : "完了") { dismiss() }.disabled(box.busy) }
            .fullScreenCover(isPresented:$scanning) {
                NavigationStack {
                    InvitationScanner(result:read).ignoresSafeArea(edges:.bottom)
                    .navigationTitle("招待QRを読み取る").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("キャンセル") { scanning = false } }
                }
            }
        }.interactiveDismissDisabled(box.busy).modifier(PrivacyCover())
    }
}

private struct PrivacyCover: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View {
        content.overlay {
            if phase != .active {
                Color(uiColor:.systemBackground).ignoresSafeArea()
                    .overlay(Image(systemName:"lock.fill").font(.largeTitle))
            }
        }
    }
}
