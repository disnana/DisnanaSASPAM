import SwiftUI
import Foundation
#if os(iOS)
import CryptoKit
import UserNotifications
import AVFoundation
import VisionKit
import UIKit
#endif

@main
struct DisnanaApprovalApp: App {
    #if os(iOS)
    @UIApplicationDelegateAdaptor(ApprovalDelegate.self) private var delegate
    #endif
    var body: some Scene {
        WindowGroup { ApprovalScreen() }
    }
}

private struct ServerSnapshot: Sendable {
    var requests: [SSHRequest] = []
    var status: String? = nil
    var keys: [FIDOKey]? = nil
}

#if os(iOS)
@MainActor
private final class ApprovalDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = InboxNotifications.shared
        return true
    }
}

@MainActor
private final class InboxNotifications: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = InboxNotifications()
    @Published var destination: ApprovalLink?
    @Published private(set) var enabled = false
    private let center = UNUserNotificationCenter.current()
    private var seen: [String: Date] = [:]

    func checkPermission() async {
        let settings = await center.notificationSettings()
        enabled = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
    }

    func requestPermission() async -> Bool {
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
        await checkPermission()
        return enabled
    }

    func markSeen(_ request: SSHRequest) { seen[request.id] = request.deadline }

    func showNew(_ requests: [SSHRequest]) async {
        guard enabled else { return }
        let now = Date()
        seen = seen.filter { $0.value > now }
        for request in requests where request.deadline > now && seen[request.id] == nil {
            seen[request.id] = request.deadline
            let content = UNMutableNotificationContent()
            content.title = "SSH承認  ·  \(request.user)@\(request.serverName)"
            content.body = "接続元IP  \(request.remoteHost)"
            content.sound = .default
            content.userInfo = ["request_id": request.id]
            do {
                try await center.add(UNNotificationRequest(identifier: "ssh-" + request.id, content: content, trigger: nil))
            } catch { seen[request.id] = nil }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let raw = response.notification.request.content.userInfo["request_id"] as? String,
              let id = UUID(uuidString: raw) else { return }
        await MainActor.run { self.destination = .request(id) }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}

@MainActor
private struct ApprovalWindowReader: UIViewRepresentable {
    let model: ApprovalModel

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.isAccessibilityElement = false
        model.presentationView = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        model.presentationView = view
    }
}

@MainActor
private final class ApprovalModel: ObservableObject {
    weak var presentationView: UIView?

    private func keyCeremony() async throws -> KeyCeremony {
        guard let window = try await PresentationReadiness.wait(resolve: { [weak self] () -> UIWindow? in
            guard let window = self?.presentationView?.window, !window.isHidden,
                  window.alpha > 0, window.rootViewController != nil,
                  UIApplication.shared.applicationState == .active else { return nil }
            if let scene = window.windowScene, scene.activationState != .foregroundActive { return nil }
            return window
        }) else { throw MobileError.noWindow }
        return KeyCeremony(window: window)
    }

    @Published var enrollments: [Enrollment] = []
    @Published var servers: [String: ServerSnapshot] = [:]
    @Published var busy: String?
    @Published var notice: String?
    @Published var loaded = false
    private(set) var refreshing = false
    private var mutation = 0

    func load() {
        do {
            enrollments = try KeyStore.load()
            loaded = true
        } catch {
            notice = error.localizedDescription
        }
    }

    func enroll(_ text: String) async -> Enrollment? {
        guard busy == nil else { return nil }
        mutation += 1
        busy = "iPhoneとYubiKeyを登録中"
        notice = nil
        defer { busy = nil }
        do {
            let invitation = try Invitation.parse(text)
            guard !enrollments.contains(where: { $0.origin == invitation.origin || $0.id == invitation.pairID }) else {
                throw MobileError.alreadyRegistered
            }
            busy = "認証ページに接続中"
            try await ApprovalAPI.checkPage(invitation.origin)
            busy = "本人確認とYubiKey認証"
            let key = try KeyStore.makeKey(pairID: invitation.pairID)
            var saved = false
            defer {
                if !saved { try? KeyStore.deleteKey(pairID: invitation.pairID) }
            }
            let device = try KeyStore.publicKey(key).base64URL
            let token = try KeyStore.randomToken()
            let tokenHash = Data(SHA256.hash(data: token)).base64URL
            let challenge = digest("saspam-enroll-v1", invitation.origin, invitation.pairID,
                                   invitation.ticket, device, tokenHash)
            let signature = try await KeyStore.sign(challenge, pairID: invitation.pairID)
            let ceremony = try await keyCeremony()
            let credential = try await ceremony.perform(origin: invitation.origin, challenge: challenge,
                                                        registrationID: invitation.pairID)
            guard let attestation = credential.response["attestationObject"],
                  Data(base64URL: attestation)?.isEmpty == false else { throw MobileError.invalidCredential }
            let credentialID = credential.id
            let fingerprint = digest("saspam-pair-v1", invitation.origin, invitation.pairID, device,
                                     tokenHash, credentialID, attestation)
                .map { String(format: "%02x", $0) }.joined()
            let profile = Enrollment(origin: invitation.origin, pairID: invitation.pairID, token: token.base64URL,
                                     credentialID: credentialID, fingerprint: fingerprint)
            // Keep the phone's copy before submitting. If the response is lost,
            // the admin can still compare this device's fingerprint.
            try KeyStore.save(profile)
            saved = true
            enrollments.append(profile)
            servers[profile.id] = ServerSnapshot(status: "有効化を待っています。")
            _ = try await ApprovalAPI.post("enroll", origin: profile.origin, body: [
                "pair_id": profile.pairID, "ticket": invitation.ticket, "device": device,
                "device_signature": signature.base64URL, "token_hash": tokenHash,
                "registration": credential.json
            ])
            notice = "登録を申請しました。管理者に照合コードを伝えてください。"
            return profile
        } catch {
            notice = error.localizedDescription
            return nil
        }
    }

    func refresh(quiet: Bool = false) async {
        guard !enrollments.isEmpty, busy == nil, !refreshing else { return }
        refreshing = true
        let revision = mutation
        if !quiet {
            busy = "承認要求を取得中"
            notice = nil
        }
        defer {
            refreshing = false
            if !quiet { busy = nil }
        }
        await withTaskGroup(of: (String, ServerSnapshot).self) { group in
            for profile in enrollments {
                group.addTask { (profile.id, await Self.fetch(profile)) }
            }
            for await (id, snapshot) in group where !Task.isCancelled && mutation == revision {
                servers[id] = snapshot
            }
        }
    }

    private nonisolated static func fetch(_ profile: Enrollment) async -> ServerSnapshot {
        do {
            let reply = try await ApprovalAPI.post("pending", origin: profile.origin, body: [
                "pair_id": profile.pairID, "token": profile.token
            ])
            let requests = (reply.requests ?? []).filter { $0.deadline > .now }
            return ServerSnapshot(requests: requests.sorted { $0.deadline < $1.deadline }, keys: reply.keys)
        } catch MobileError.network(403) {
            return ServerSnapshot(status: "登録の有効化、または失効状況を確認してください。")
        } catch is URLError where profile.usesTailnet {
            return ServerSnapshot(status: "接続できません。Tailscaleの接続を確認してください。")
        } catch {
            return ServerSnapshot(status: error.localizedDescription)
        }
    }

    func approve(_ request: SSHRequest, on enrollment: Enrollment) async -> Bool {
        guard enrollments.contains(where: { $0.id == enrollment.id }), busy == nil else { return false }
        guard servers[enrollment.id]?.requests.contains(request) == true, request.deadline > .now else {
            notice = "この要求は現在、承認待ちにありません。"
            return false
        }
        mutation += 1
        busy = "本人確認とYubiKey認証"
        notice = nil
        defer { busy = nil }
        do {
            guard request.deadline > .now else { throw MobileError.expired }
            busy = "認証ページに接続中"
            try await ApprovalAPI.checkPage(enrollment.origin)
            guard request.deadline > .now else { throw MobileError.expired }
            busy = "本人確認とYubiKey認証"
            let challenge = request.challenge(for: enrollment)
            let deviceSignature = try await KeyStore.sign(challenge, pairID: enrollment.pairID)
            let ceremony = try await keyCeremony()
            guard request.deadline > .now else { throw MobileError.expired }
            let keys = servers[enrollment.id]?.keys?.map(\.id) ?? [enrollment.credentialID]
            guard !keys.isEmpty else { throw MobileError.invalidCredential }
            let credential = try await ceremony.perform(origin: enrollment.origin, challenge: challenge,
                                                        credentials: keys)
            guard request.deadline > .now else { throw MobileError.expired }
            let result = try await ApprovalAPI.post("approve", origin: enrollment.origin, body: [
                "request_id": request.requestID,
                "proof": [
                    "pair_id": enrollment.pairID, "token": enrollment.token,
                    "device_signature": deviceSignature.base64URL,
                    "assertion": credential.json
                ]
            ])
            guard result.status == "approved" || result.status == "pending" else { throw MobileError.unexpectedReply }
            servers[enrollment.id]?.requests.removeAll { $0.id == request.id }
            notice = result.status == "pending"
                ? "承認を記録しました。別の承認者を待っています。"
                : "\(request.serverName) へのSSH接続を承認しました。"
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func changeKey(on enrollment: Enrollment, replacing: FIDOKey?, label: String) async -> Bool {
        guard busy == nil else { return false }
        mutation += 1
        busy = "新しいFIDOキーを登録中"
        notice = nil
        defer { busy = nil }
        do {
            busy = "認証ページに接続中"
            try await ApprovalAPI.checkPage(enrollment.origin)
            busy = "YubiKeyを確認中"
            let fresh = try await ApprovalAPI.post("pending", origin: enrollment.origin, body: [
                "pair_id": enrollment.pairID, "token": enrollment.token
            ])
            guard let version = fresh.keyVersion, let deadline = fresh.keyDeadline,
                  let keys = fresh.keys, !keys.isEmpty else { throw MobileError.unsupportedKeyManagement }
            let keyIDs = keys.map(\.id)
            let target = replacing?.id ?? ""
            guard replacing == nil ? keys.count < 5 : keyIDs.contains(target) else {
                throw MobileError.unsupportedKeyManagement
            }
            let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = digest("saspam-key-register-v1", enrollment.origin, enrollment.pairID,
                                   String(version), String(deadline), label, target)
            let ceremony = try await keyCeremony()
            let registration = try await ceremony.perform(origin: enrollment.origin, challenge: candidate,
                                                           registrationID: enrollment.pairID, credentials: keyIDs)
            guard let encoded = registration.response["attestationObject"],
                  let attestation = Data(base64URL: encoded), !attestation.isEmpty else { throw MobileError.invalidCredential }
            let payload = digest("saspam-key-change-v1", candidate.base64URL, registration.id,
                                 Data(SHA256.hash(data: attestation)).base64URL)
            busy = "登録済みキーで変更を承認"
            let deviceSignature = try await KeyStore.sign(payload, pairID: enrollment.id,
                                                         reason: "FIDOキーの追加・交換を承認")
            let confirmation = try await keyCeremony()
            guard Date().timeIntervalSince1970 < Double(deadline) else { throw MobileError.expired }
            let previous = try await confirmation.perform(origin: enrollment.origin, challenge: payload,
                                                      credentials: keyIDs)
            _ = try await ApprovalAPI.post("keys/change", origin: enrollment.origin, body: [
                "pair_id": enrollment.pairID, "token": enrollment.token,
                "key_version": version, "key_deadline": deadline,
                "label": label, "replace": target,
                "registration": registration.json, "assertion": previous.json,
                "device_signature": deviceSignature.base64URL
            ])
            servers[enrollment.id] = await Self.fetch(enrollment)
            notice = replacing == nil ? "FIDOキーを追加しました。" : "FIDOキーを交換しました。"
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }

    func forget(_ enrollment: Enrollment) -> Bool {
        guard busy == nil else { return false }
        mutation += 1
        do {
            try KeyStore.forget(enrollment)
            enrollments.removeAll { $0.id == enrollment.id }
            servers.removeValue(forKey: enrollment.id)
            notice = "端末内の登録情報を削除しました。"
            return true
        } catch {
            notice = error.localizedDescription
            return false
        }
    }
}

#else
@MainActor
private final class ApprovalModel: ObservableObject {
    @Published var enrollments: [Enrollment] = []
    @Published var servers: [String: ServerSnapshot] = [:]
    @Published var busy: String?
    @Published var notice: String?
    @Published var loaded = false

    private func profile(_ id: String, _ host: String) -> Enrollment {
        Enrollment(origin: "https://\(host)", pairID: id, token: "", credentialID: "",
                   fingerprint: "c82fd955b89d709f2f6bbde67fd0d44d78ef3d85cdc7eb64ba2e1f4808ea9d772")
    }

    func load() {
        let expiry = Int64(Date().timeIntervalSince1970) + 105
        enrollments = [
            profile("745356a8-3832-4e52-857b-a81f1f3a16be", "prod-01.demo-tailnet.ts.net"),
            profile("bc43c499-7546-4d07-9d64-75df2f7c8045", "staging-01.demo-tailnet.ts.net"),
            profile("1e0864e2-1904-4fa3-9c25-d1eb64782062", "lab-01.demo-tailnet.ts.net")
        ]
        servers = [
            enrollments[0].id: ServerSnapshot(requests: [
                SSHRequest(requestID: "cf4275cf-5b0d-44be-a464-dc19c067c6ad", serverName: "prod-01",
                           user: "deploy", remoteHost: "100.89.12.34", expiresUnix: expiry)
            ], keys: [FIDOKey(id: "demokey-one", label: "普段のYubiKey"),
                      FIDOKey(id: "demokey-two", label: "予備のYubiKey")]),
            enrollments[1].id: ServerSnapshot(requests: [
                SSHRequest(requestID: "6e854ba9-5c81-487f-b98e-39715a12f94a", serverName: "staging-01",
                           user: "ubuntu", remoteHost: "fd7a:115c:a1e0::b01:124a", expiresUnix: expiry + 60)
            ], keys: [FIDOKey(id: "demokey-stage", label: "YubiKey")]),
            enrollments[2].id: ServerSnapshot(status: "接続できません。Tailscaleの接続を確認してください。")
        ]
        loaded = true
    }

    func enroll(_ text: String) async -> Enrollment? {
        guard !enrollments.contains(where: { $0.host == "sandbox.demo-tailnet.ts.net" }) else {
            notice = "デモ用サーバーは登録済みです。"
            return nil
        }
        let added = profile("3d57a44b-d921-47da-8bfb-96cc24776053", "sandbox.demo-tailnet.ts.net")
        enrollments.append(added)
        servers[added.id] = ServerSnapshot(status: "有効化を待っています。")
        notice = "デモ用サーバーを追加しました。"
        return added
    }

    func refresh(quiet: Bool = false) async { if !quiet { notice = nil } }

    func changeKey(on enrollment: Enrollment, replacing: FIDOKey?, label: String) async -> Bool {
        let keys = servers[enrollment.id]?.keys ?? []
        servers[enrollment.id]?.keys = keys.filter { $0.id != replacing?.id }
            + [FIDOKey(id: UUID().uuidString, label: label)]
        notice = replacing == nil ? "デモのFIDOキーを追加しました。" : "デモのFIDOキーを交換しました。"
        return true
    }

    func approve(_ request: SSHRequest, on enrollment: Enrollment) async -> Bool {
        guard servers[enrollment.id]?.requests.contains(request) == true, request.deadline > .now else {
            return false
        }
        busy = "本人確認とYubiKey認証"
        defer { busy = nil }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled, request.deadline > .now else { return false }
        servers[enrollment.id]?.requests.removeAll { $0.id == request.id }
        notice = "\(request.serverName) のデモ承認が完了しました。"
        return true
    }

    func forget(_ enrollment: Enrollment) -> Bool {
        enrollments.removeAll { $0.id == enrollment.id }
        servers.removeValue(forKey: enrollment.id)
        notice = "デモ用サーバーを削除しました。"
        return true
    }
}
#endif

private enum Layout {
    static let small: CGFloat = 8
    static let inset: CGFloat = 16
    static let margin: CGFloat = 20
    static let section: CGFloat = 24
    static let corner: CGFloat = 24
    static let target: CGFloat = 44
    static let column: CGFloat = 540
}

private struct ApprovalPalette {
    let canvas: Color
    let surface: Color
    let ink: Color
    let secondary: Color
    let separator: Color
    let accent: Color
    let accentFill: Color
    let warning: Color

    init(dark: Bool) {
        canvas = Self.rgb(dark ? 0x090A0F : 0xF3F4F9)
        surface = Self.rgb(dark ? 0x1B1C24 : 0xFFFFFF)
        ink = Self.rgb(dark ? 0xFFFFFF : 0x111116)
        secondary = Self.rgb(dark ? 0xB6B6BE : 0x62626C)
        separator = Self.rgb(dark ? 0x38383A : 0xE4E4EA)
        accent = Self.rgb(dark ? 0x84BCFF : 0x075EC9)
        accentFill = Self.rgb(dark ? 0x193556 : 0xE7F0FF)
        warning = Self.rgb(dark ? 0xFFD392 : 0x864707)
    }

    static let action = rgb(0x075EC9)
    static let blue = [rgb(0x58CFFF), rgb(0x226CF8), rgb(0x1641D8)]
    static let violet = [rgb(0xD9A0FF), rgb(0x9761EF), rgb(0x5A3BC2)]
    static let teal = [rgb(0x50E1D6), rgb(0x00A2AD), rgb(0x03617B)]
    static let lightMist = [rgb(0xD9E8FF), rgb(0xECEBFC), rgb(0xF3F4F9)]
    static let darkMist = [rgb(0x182849), rgb(0x161729), rgb(0x090A0F)]

    private static func rgb(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 255) / 255,
              green: Double((hex >> 8) & 255) / 255,
              blue: Double(hex & 255) / 255)
    }
}

@MainActor
private struct ApprovalScreen: View {
    private enum Route: Hashable {
        case home
        case servers
        case add
        case settings(Enrollment)
        case keyChange(Enrollment, FIDOKey?)
        case notifications
        case request(Enrollment, SSHRequest)
    }

    private struct PendingApproval: Identifiable {
        let enrollment: Enrollment
        let request: SSHRequest
        var id: String { "\(enrollment.id)/\(request.id)" }
    }

    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var model = ApprovalModel()
    #if os(iOS)
    @State private var root = Route.home
    @State private var pages: [Route] = []
    @State private var scanning = false
    private var route: Route {
        get { pages.last ?? root }
        nonmutating set {
            switch newValue {
            case .home, .servers, .notifications:
                pages = []
                root = newValue
            case .request:
                root = .home
                pages = [newValue]
            case .keyChange(let profile, _):
                pages = [.settings(profile), newValue]
            case .add, .settings:
                pages = [newValue]
            }
        }
    }
    #else
    @State private var route = Route.home
    #endif
    @State private var now = Date()
    #if os(iOS)
    @State private var invitation = ""
    #else
    @State private var invitation = "デモ用の招待"
    #endif
    @State private var confirmForget = false
    @State private var serverQuery = ""
    @State private var keyLabel = ""
    #if os(iOS)
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var inboxNotifications = InboxNotifications.shared
    #endif

    private var palette: ApprovalPalette { ApprovalPalette(dark: colorScheme == .dark) }

    private var backdrop: some View {
        VStack(spacing: 0) {
            LinearGradient(colors: colorScheme == .dark ? ApprovalPalette.darkMist : ApprovalPalette.lightMist,
                           startPoint: .top, endPoint: .bottom).frame(height: 360)
            palette.canvas
        }
        .ignoresSafeArea()
    }

    private var pending: [PendingApproval] {
        model.enrollments.flatMap { enrollment in
            (model.servers[enrollment.id]?.requests ?? [])
                .filter { $0.deadline > now }
                .map { PendingApproval(enrollment: enrollment, request: $0) }
        }
        .sorted {
            if $0.request.deadline == $1.request.deadline { return $0.id < $1.id }
            return $0.request.deadline < $1.request.deadline
        }
    }

    private var clockIsVisible: Bool {
        switch route {
        case .home: !pending.isEmpty
        case .request(_, let request): request.deadline > now
        default: false
        }
    }

    var body: some View {
        Group {
            #if os(iOS)
            NavigationStack(path: $pages) {
                tabs(selectedTab)
                    .navigationDestination(for: Route.self) { target in
                        Group {
                            switch target {
                            case .request(let enrollment, let request): connection(enrollment, request)
                            case .add: addServer
                            case .settings(let enrollment): serverSettings(enrollment)
                            case .keyChange(let enrollment, let key): keyChange(enrollment, replacing: key)
                            default: EmptyView()
                            }
                        }
                        .background(backdrop)
                        .navigationBarTitleDisplayMode(.inline)
                        .navigationBarBackButtonHidden(model.busy != nil)
                    }
            }
            #else
            switch route {
            case .home, .servers, .notifications: tabs(selectedTab)
            case .request(let enrollment, let request): connection(enrollment, request)
            case .add: addServer
            case .settings(let enrollment): serverSettings(enrollment)
            case .keyChange(let enrollment, let key): keyChange(enrollment, replacing: key)
            }
            #endif
        }
        .foregroundStyle(palette.ink)
        .background(backdrop)
        .task {
            if !model.loaded { model.load() }
            if !model.enrollments.isEmpty { await model.refresh() }
        }
        .task(id: clockIsVisible) {
            guard clockIsVisible else { return }
            while !Task.isCancelled {
                now = Date()
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
            }
        }
        #if os(iOS)
        .background(ApprovalWindowReader(model: model).allowsHitTesting(false))
        .task(id: scenePhase) {
            guard scenePhase == .active else { return }
            now = Date()
            await inboxNotifications.checkPermission()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(8)) }
                catch { return }
                await model.refresh(quiet: true)
                guard !Task.isCancelled else { return }
                await inboxNotifications.showNew(model.servers.values.flatMap(\.requests))
            }
        }
        .onOpenURL { url in
            if let link = ApprovalLink(url) { inboxNotifications.destination = link }
        }
        .task(id: inboxNotifications.destination) {
            guard let link = inboxNotifications.destination else { return }
            while model.busy != nil || model.refreshing || scenePhase != .active {
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            if !model.loaded { model.load() }
            guard model.loaded else { inboxNotifications.destination = nil; return }
            scanning = false
            go(to: .home)
            await model.refresh()
            guard !Task.isCancelled, inboxNotifications.destination == link else { return }
            now = Date()
            let items = pending
            if case .request = link {
                if let index = link.uniqueIndex(in: items.map({ $0.request.id })) {
                    let item = items[index]
                    inboxNotifications.markSeen(item.request)
                    go(to: .request(item.enrollment, item.request))
                } else {
                    model.notice = "通知の接続要求を確認できません。期限切れ、承認済み、または通信状態を確認してください。"
                }
            }
            inboxNotifications.destination = nil
        }
        #endif
    }

    private enum MainTab {
        case home, servers, notifications
    }

    private var selectedTab: MainTab {
        #if os(iOS)
        switch root {
        case .servers: .servers
        case .notifications: .notifications
        default: .home
        }
        #else
        switch route {
        case .servers: .servers
        case .notifications: .notifications
        default: .home
        }
        #endif
    }

    @ViewBuilder
    private func tabs(_ selection: MainTab) -> some View {
        #if os(iOS)
        TabView(selection: Binding(get: { selection }, set: { tab in
            guard model.busy == nil else { return }
            go(to: tab == .home ? .home : tab == .servers ? .servers : .notifications)
        })) {
            inbox.background(backdrop)
                .tabItem { Label("承認", systemImage: "tray.fill") }.tag(MainTab.home)
                .badge(pending.count)
            serverList.background(backdrop)
                .tabItem { Label("サーバー", systemImage: "server.rack") }.tag(MainTab.servers)
            notificationSettings.background(backdrop)
                .tabItem { Label("通知", systemImage: "bell.fill") }.tag(MainTab.notifications)
        }
        .tint(palette.accent)
        #else
        VStack(spacing: 0) {
            switch selection {
            case .home: inbox
            case .servers: serverList
            case .notifications: notificationSettings
            }
            HStack(spacing: 6) {
                tabButton("承認", icon: "tray", selected: selection == .home, route: .home)
                tabButton("サーバー", icon: "server.rack", selected: selection == .servers, route: .servers)
                tabButton("通知", icon: "bell", selected: selection == .notifications, route: .notifications)
            }
            .padding(5)
            .frame(maxWidth: 480)
            .background(palette.surface, in: Capsule())
            .shadow(color: Color.black.opacity(0.1), radius: 12, y: 4)
            .padding(.horizontal, 24).padding(.vertical, 8)
        }
        #endif
    }

    private func tabButton(_ title: String, icon: String, selected: Bool, route: Route) -> some View {
        Button { go(to: route) } label: {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.title3).frame(height: 23)
                    .accessibilityHidden(true)
                Text(title).font(.caption).bold()
            }
            .foregroundStyle(selected ? palette.accent : palette.secondary)
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(selected ? palette.canvas : Color.clear, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(model.busy != nil)
    }

    private var inbox: some View {
        let approvals = pending
        let issues = model.enrollments.filter { model.servers[$0.id]?.status != nil }
        let waiting = model.enrollments.contains { model.servers[$0.id] == nil }
        return ScrollView {
            VStack(alignment: .leading, spacing: Layout.section) {
                HStack {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("SSH承認").font(.largeTitle).bold().accessibilityAddTraits(.isHeader)
                        if !approvals.isEmpty {
                            Text("承認待ち \(approvals.count)件").font(.subheadline).foregroundStyle(palette.secondary)
                        }
                    }
                    Spacer(minLength: Layout.small)
                    #if !os(iOS)
                    Text("デモ").font(.footnote).foregroundStyle(palette.secondary)
                    #endif
                    if !model.enrollments.isEmpty {
                        iconButton("更新", icon: "arrow.clockwise") { Task { await model.refresh() } }
                            .disabled(model.busy != nil)
                    }
                }
                activity
                if !approvals.isEmpty {
                    VStack(spacing: Layout.inset) {
                        ForEach(approvals) { approval in requestRow(approval) }
                    }
                } else if model.loaded && model.busy == nil {
                    if model.enrollments.isEmpty {
                        Text("招待を使って最初のサーバーを登録してください。")
                        actionButton("サーバーを追加", icon: "plus", disabled: false) { go(to: .add) }
                    } else if waiting {
                        loading("承認リクエストを取得中")
                    } else if issues.count < model.enrollments.count {
                        VStack(spacing: Layout.small) {
                            Image(systemName: "tray").font(.largeTitle).foregroundStyle(palette.secondary)
                            Text(issues.isEmpty ? "承認待ちはありません" : "取得できた範囲では承認待ちはありません")
                                .font(.headline).multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity).padding(.vertical, Layout.section)
                    }
                }
                if let first = issues.first {
                    Button {
                        serverQuery = ""
                        if issues.count == 1 { go(to: .settings(first)) } else { go(to: .servers) }
                    } label: {
                        HStack(spacing: Layout.small) {
                            Image(systemName: "info.circle").font(.title3).foregroundStyle(palette.warning)
                                .frame(width: 36, height: 36).background(palette.warning.opacity(0.12), in: Circle())
                            VStack(alignment: .leading, spacing: 4) {
                                Text(issues.count == 1 ? first.host : "サーバー \(issues.count)台")
                                    .font(.subheadline).bold()
                                Text("承認リクエストを取得できません").font(.footnote).foregroundStyle(palette.secondary)
                            }
                            .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            chevron
                        }
                        .frame(minHeight: Layout.target).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(model.busy != nil)
                }
            }
            .padding(Layout.margin).frame(maxWidth: Layout.column).frame(maxWidth: .infinity)
        }
        .refreshable { await model.refresh() }
    }

    private var divider: some View {
        Rectangle().fill(palette.separator).frame(height: 1)
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.caption).bold()
            .foregroundStyle(palette.secondary).opacity(0.65).accessibilityHidden(true)
    }

    // The mark is a visual landmark only. The registered host remains visible.
    private func hostMark(_ host: String, size: CGFloat) -> some View {
        let index = host.utf8.reduce(0) { ($0 * 31 + Int($1)) % 997 }
        let colors = [ApprovalPalette.blue, ApprovalPalette.violet, ApprovalPalette.teal][index % 3]
        return ZStack {
            RoundedRectangle(cornerRadius: size * 0.27)
                .fill(LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: colors[1].opacity(0.26), radius: size * 0.14, y: size * 0.08)
            VStack(spacing: size * 0.065) {
                ForEach(0..<2, id: \.self) { row in
                    HStack(spacing: size * 0.05) {
                        Circle().fill(colors[1]).frame(width: size * 0.075, height: size * 0.075)
                        Spacer(minLength: 0)
                        Capsule().fill(colors[1]).frame(width: size * 0.17, height: size * 0.045)
                    }
                    .padding(.horizontal, size * 0.07)
                    .frame(width: size * 0.6, height: size * 0.21)
                    .background(Color.white.opacity(row == 0 ? 1 : 0.85), in: RoundedRectangle(cornerRadius: size * 0.06))
                }
            }
        }
        .frame(width: size, height: size).accessibilityHidden(true)
    }

    private func requestRow(_ approval: PendingApproval) -> some View {
        let request = approval.request
        let host = approval.enrollment.host
        let urgent = remainingSeconds(request) <= 30
        return Button { go(to: .request(approval.enrollment, request)) } label: {
            VStack(alignment: .leading, spacing: Layout.inset) {
                HStack(spacing: 14) {
                    hostMark(host, size: 48)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(request.serverName).font(.title2).bold()
                        Text("ログイン先ユーザー  " + request.user).font(.subheadline).foregroundStyle(palette.secondary)
                    }
                    Spacer(minLength: 0)
                    chevron
                }
                VStack(alignment: .leading, spacing: 9) {
                    addressLine("server.rack", text: host)
                    addressLine("network", text: "接続元IP  " + request.remoteHost)
                }
                divider
                HStack(spacing: 6) {
                    Image(systemName: "clock")
                    Text("残り " + clockText(request)).monospacedDigit()
                    Spacer(minLength: Layout.small)
                    Text("詳細を確認").bold().foregroundStyle(palette.accent)
                }
                .font(.subheadline).foregroundStyle(urgent ? palette.warning : palette.secondary)
            }
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(Layout.margin)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            .shadow(color: Color.black.opacity(0.045), radius: 10, y: 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(request.serverName)、\(host)、ユーザー \(request.user)、接続元 \(request.remoteHost)")
        .accessibilityValue(remainingLabel(request))
        .accessibilityHint("接続内容を確認")
        .disabled(model.busy != nil)
    }

    private func addressLine(_ symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: Layout.small) {
            Image(systemName: symbol).frame(width: 20).accessibilityHidden(true)
            Text(text).monospacedDigit().fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline).foregroundStyle(palette.secondary)
    }

    private var visibleServers: [Enrollment] {
        let query = serverQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        return model.enrollments.filter { query.isEmpty || $0.host.localizedCaseInsensitiveContains(query) }
    }

    private var serverList: some View {
        let results = visibleServers
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 9) {
                    Text("サーバー").font(.largeTitle).bold().accessibilityAddTraits(.isHeader)
                    Spacer()
                    if !model.enrollments.isEmpty {
                        iconButton("更新", icon: "arrow.clockwise") { Task { await model.refresh() } }
                            .disabled(model.busy != nil)
                    }
                    iconButton("サーバーを追加", icon: "plus", emphasized: true) { go(to: .add) }
                        .disabled(!model.loaded || model.busy != nil)
                }
                if !model.enrollments.isEmpty || !serverQuery.isEmpty {
                    HStack(spacing: Layout.small) {
                        Image(systemName: "magnifyingglass").foregroundStyle(palette.secondary)
                        TextField("ホスト名で検索", text: $serverQuery)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .frame(minHeight: Layout.target)
                        if !serverQuery.isEmpty {
                            Button { serverQuery = "" } label: {
                                Image(systemName: "xmark").frame(width: Layout.target, height: Layout.target)
                            }
                            .accessibilityLabel("検索をクリア")
                        }
                    }
                    .padding(.horizontal, Layout.inset)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
                }
                activity
                if model.loaded && results.isEmpty {
                    Text(model.enrollments.isEmpty ? "右上の＋からサーバーを追加できます。" : "該当するサーバーがありません。")
                        .foregroundStyle(palette.secondary)
                }
                VStack(spacing: 0) {
                    ForEach(results) { enrollment in
                        if enrollment.id != results.first?.id { divider.padding(.leading, Layout.inset) }
                        serverCard(enrollment)
                    }
                }
                .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            }
            .padding(.horizontal, Layout.margin)
            .padding(.vertical, 16)
            .frame(maxWidth: Layout.column)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await model.refresh() }
    }

    private func serverCard(_ enrollment: Enrollment) -> some View {
        let snapshot = model.servers[enrollment.id]
        return Button {
            go(to: .settings(enrollment))
        } label: {
            HStack(spacing: 12) {
                hostMark(enrollment.host, size: 44)
                VStack(alignment: .leading, spacing: 5) {
                    Text(enrollment.displayName).font(.headline)
                    Text(enrollment.host).font(.footnote).foregroundStyle(palette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if snapshot?.status != nil {
                        Label("情報を取得できません", systemImage: "info.circle").font(.footnote).foregroundStyle(palette.warning)
                    } else if let keys = snapshot?.keys {
                        Label("FIDOキー \(keys.count)本", systemImage: "key")
                            .font(.footnote).foregroundStyle(palette.secondary)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                chevron
            }
            .padding(Layout.inset)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint("登録情報とFIDOキーを表示")
        .disabled(model.busy != nil)
    }

    private func remainingSeconds(_ request: SSHRequest) -> Int {
        let seconds = request.deadline.timeIntervalSince(now)
        return Int(min(max(0, seconds.rounded(.up)), 3_599))
    }

    private func clockText(_ request: SSHRequest) -> String {
        let seconds = remainingSeconds(request)
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func remainingLabel(_ request: SSHRequest) -> String {
        let seconds = remainingSeconds(request)
        return "残り \(seconds / 60)分\(seconds % 60)秒"
    }

    #if os(iOS)
    private func readInvite(_ text: String?) {
        scanning = false
        guard let text, text.utf8.count <= 4096, (try? Invitation.parse(text)) != nil else {
            invitation = ""
            model.notice = text == nil ? "カメラを使えません。招待JSONをペーストしてください。" : "有効な招待を読み取れませんでした。"
            return
        }
        model.notice = nil
        invitation = text
    }
    #endif

    private var addServer: some View {
        page("サーバーを追加", back: .servers) {
            VStack(alignment: .leading, spacing: 13) {
                Text("管理者からの招待").font(.headline)
                #if os(iOS)
                Button {
                    Task {
                        guard DataScannerViewController.isSupported,
                              await AVCaptureDevice.requestAccess(for: .video),
                              DataScannerViewController.isAvailable else { readInvite(nil); return }
                        scanning = true
                    }
                } label: {
                    Label("招待QRコードを読み取る", systemImage: "qrcode.viewfinder")
                        .frame(maxWidth: .infinity, minHeight: Layout.target)
                }
                .buttonStyle(.bordered)
                .disabled(model.busy != nil)
                .sheet(isPresented: $scanning) {
                    NavigationStack {
                        InvitationScanner(result: readInvite)
                            .navigationTitle("招待QRコード")
                            .navigationBarTitleDisplayMode(.inline)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("キャンセル") { scanning = false }
                                }
                            }
                    }
                }
                HStack {
                    Text("招待JSON").foregroundStyle(palette.secondary)
                    Spacer()
                    PasteButton(payloadType: String.self) { values in readInvite(values.first) }
                }
                .disabled(model.busy != nil)
                if let invite = try? Invitation.parse(invitation) {
                    Text("登録先を確認").font(.subheadline).foregroundStyle(palette.secondary)
                    Text(invite.origin).font(.headline).fixedSize(horizontal: false, vertical: true)
                }
                #else
                SecureField("招待JSONを貼り付け", text: $invitation)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityLabel("招待JSON")
                    .padding(12)
                    .background(palette.canvas, in: RoundedRectangle(cornerRadius: 10))
                #endif
                actionButton("iPhoneとYubiKeyを登録", icon: "key",
                             disabled: invitation.isEmpty || model.busy != nil) {
                    let text = invitation
                    Task {
                        if let enrollment = await model.enroll(text) {
                            invitation = ""
                            route = .settings(enrollment)
                        }
                    }
                }
            }
            .padding(Layout.inset)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            activity
        }
    }

    private func serverSettings(_ enrollment: Enrollment) -> some View {
        page("登録情報", back: .servers) {
            destination(enrollment.displayName, host: enrollment.host)
            if let message = model.servers[enrollment.id]?.status {
                Text(message).font(.subheadline).foregroundStyle(palette.warning)
            }
            VStack(alignment: .leading, spacing: 12) {
                Text("管理者と照合").font(.headline)
                valueBlock("登録ID", value: enrollment.pairID)
                Rectangle().fill(palette.separator).frame(height: 1)
                valueBlock("照合コード", value: enrollment.fingerprint)
            }
            .padding(Layout.inset)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))

            if let keys = model.servers[enrollment.id]?.keys {
                VStack(alignment: .leading, spacing: 12) {
                    Text("FIDOキー").font(.headline)
                    ForEach(keys) { key in
                        HStack {
                            Text(key.label).font(.subheadline)
                            Spacer()
                            Button("交換") {
                                keyLabel = ""
                                go(to: .keyChange(enrollment, key))
                            }
                            .accessibilityLabel("\(key.label)を交換")
                            .foregroundStyle(palette.accent)
                        }
                        .frame(minHeight: Layout.target)
                    }
                    if keys.count < 5 {
                        Button("予備キーを追加", systemImage: "plus") {
                            keyLabel = ""
                            go(to: .keyChange(enrollment, nil))
                        }
                        .foregroundStyle(palette.accent)
                    }
                }
                .padding(Layout.inset)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            }


            activity
            Button("このiPhoneから登録を削除", role: .destructive) { confirmForget = true }
                .frame(minHeight: Layout.target)
                .disabled(model.busy != nil)
        }
        .confirmationDialog("このiPhoneから登録を削除しますか？", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("このiPhoneから削除", role: .destructive) {
                if model.forget(enrollment) { route = .servers }
            }
        } message: {
            Text("サーバーでの失効は管理者に依頼してください。")
        }
    }

    private func keyChange(_ enrollment: Enrollment, replacing key: FIDOKey?) -> some View {
        let label = keyLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        return page(key == nil ? "予備キーを追加" : "FIDOキーを交換", back: .settings(enrollment)) {
            VStack(alignment: .leading, spacing: 12) {
                if let key { Text("交換するキー：\(key.label)").font(.headline) }
                Text("先に新しいキーを登録し、次に登録済みのキー1本と生体認証で変更を承認します。")
                    .font(.subheadline).foregroundStyle(palette.secondary)
                TextField("新しいキーの名前", text: $keyLabel)
                    .padding(12)
                    .background(palette.canvas, in: RoundedRectangle(cornerRadius: 10))
                actionButton(key == nil ? "登録を始める" : "交換を始める", icon: "key",
                             disabled: label.isEmpty || label.utf8.count > 64 || model.busy != nil) {
                    Task {
                        if await model.changeKey(on: enrollment, replacing: key, label: label) {
                            route = .settings(enrollment)
                        }
                    }
                }
            }
            .padding(Layout.inset)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            activity
        }
    }

    private var notificationSettings: some View {
        page("通知", back: nil) {
            VStack(alignment: .leading, spacing: 12) {
                Text("アプリの使用中").font(.headline)
                Text("8秒ごとに確認し、接続元IPとログイン先ユーザーを要求ごとに通知します。")
                    .font(.subheadline).foregroundStyle(palette.secondary)
                #if os(iOS)
                if inboxNotifications.enabled {
                    Label("通知は有効です", systemImage: "checkmark")
                        .font(.subheadline).foregroundStyle(palette.accent)
                } else {
                    Button("通知を許可") {
                        Task {
                            if !(await inboxNotifications.requestPermission()) {
                                model.notice = "iPhoneの「設定」から通知を許可できます。"
                            }
                        }
                    }
                    .foregroundStyle(palette.accent)
                }
                #else
                Label("実機で通知を許可", systemImage: "bell")
                    .font(.subheadline).foregroundStyle(palette.accent)
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Layout.inset)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            VStack(alignment: .leading, spacing: 8) {
                Text("ロック中の通知").font(.headline)
                Text("個人署名版はBarkで受信します。通知をタップすると、対象の接続要求を取得して詳細を開きます。")
                    .font(.subheadline).foregroundStyle(palette.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Layout.inset)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
            activity
        }
    }

    private func connection(_ enrollment: Enrollment, _ request: SSHRequest) -> some View {
        let seconds = remainingSeconds(request)
        let snapshot = model.servers[enrollment.id]
        let open = snapshot?.requests.contains(request) == true && snapshot?.status == nil
        let canApprove = seconds > 0 && open && model.busy == nil
        let status = seconds == 0 ? "承認期限が切れました。" : snapshot?.status
            ?? (open ? nil : "この要求は現在、承認待ちにありません。")
        return VStack(spacing: 0) {
            page("接続内容を確認") {
                destination(request.serverName, host: enrollment.host)
                if let status {
                    Text(status).font(.subheadline).foregroundStyle(palette.warning)
                }
                VStack(spacing: 0) {
                    detailRow("ログイン先ユーザー", value: request.user, symbol: "person")
                    Rectangle().fill(palette.separator).frame(height: 1)
                    detailRow("接続元IP", value: request.remoteHost, symbol: "network")
                    divider
                    detailRow("残り時間", value: clockText(request), symbol: "clock")
                        .monospacedDigit().foregroundStyle(seconds <= 30 ? palette.warning : palette.ink)

                }
                .padding(.horizontal, 16)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: Layout.corner))
                activity
                if status == nil {
                    Text("自分で開始した接続か確認してください。生体認証のあと、YubiKeyを使います。")
                        .font(.subheadline).foregroundStyle(palette.secondary)
                        .padding(.horizontal, Layout.small)
                }
            }
            VStack {
                actionButton(seconds == 0 ? "期限切れ" : "YubiKeyで承認", icon: "key", disabled: !canApprove) {
                    Task {
                        if await model.approve(request, on: enrollment) { route = .home }
                    }
                }
            }
            .padding(Layout.margin).frame(maxWidth: Layout.column)
        }
    }

    private func page<Content: View>(_ title: String, back: Route? = .home,
                                    @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        ScrollView {
            VStack(alignment: .leading, spacing: Layout.inset, content: content)
                .padding(Layout.margin).frame(maxWidth: Layout.column).frame(maxWidth: .infinity)
        }
        .navigationTitle(title)
        #else
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if let back {
                    iconButton("戻る", icon: "chevron.left") { go(to: back) }
                        .disabled(model.busy != nil)
                    Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                        .frame(maxWidth: .infinity)
                    Spacer().frame(width: 44).accessibilityHidden(true)
                } else {
                    Text(title).font(.largeTitle).bold().accessibilityAddTraits(.isHeader)
                    Spacer()
                }
            }
            .padding(.horizontal, Layout.margin)
            .padding(.vertical, 8)
            .frame(maxWidth: Layout.column)
            .frame(maxWidth: .infinity)

            ScrollView {
                VStack(alignment: .leading, spacing: 16, content: content)
                    .padding(.horizontal, Layout.margin)
                    .padding(.vertical, 14)
                    .frame(maxWidth: Layout.column)
                    .frame(maxWidth: .infinity)
            }
        }
        #endif
    }

    private func destination(_ name: String, host: String) -> some View {
        VStack(spacing: Layout.small) {
            hostMark(host, size: 78).padding(.bottom, Layout.small)
            Text(name).font(.largeTitle).bold().fixedSize(horizontal: false, vertical: true)
            if host != name {
                Text(host).font(.subheadline).foregroundStyle(palette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity).padding(.vertical, Layout.inset)
    }

    @ViewBuilder
    private func detailRow(_ label: String, value: String, symbol: String) -> some View {
        if value.utf8.count > 18 {
            VStack(alignment: .leading, spacing: Layout.small) {
                HStack(spacing: Layout.small) {
                    Image(systemName: symbol).frame(width: 24).accessibilityHidden(true)
                    Text(label)
                }.foregroundStyle(palette.secondary)
                Text(value).bold().textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.subheadline).frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 18)
        } else {
            compactRow(label, value: value, symbol: symbol)
        }
    }

    private func compactRow(_ label: String, value: String, symbol: String) -> some View {
        HStack(spacing: Layout.small) {
            Image(systemName: symbol).frame(width: 24).foregroundStyle(palette.secondary)
                .accessibilityHidden(true)
            Text(label).foregroundStyle(palette.secondary)
            Spacer(minLength: 0)
            Text(value).bold().multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
        }
        .font(.subheadline).padding(.vertical, 18)
    }

    private func valueBlock(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.footnote).foregroundStyle(palette.secondary)
            Text(value).font(.footnote.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func iconButton(_ title: String, icon: String, emphasized: Bool = false,
                            action: @escaping () -> Void) -> some View {
        #if os(iOS) && compiler(>=6.2)
        if #available(iOS 26.0, *) {
            Button(action: action) {
                Image(systemName: icon).font(.headline).frame(width: 32, height: 32)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle).accessibilityLabel(title)
        } else {
            classicIcon(title, icon: icon, emphasized: emphasized, action: action)
        }
        #else
        classicIcon(title, icon: icon, emphasized: emphasized, action: action)
        #endif
    }

    private func classicIcon(_ title: String, icon: String, emphasized: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.headline)
                .foregroundStyle(emphasized ? palette.accent : palette.ink)
                .frame(width: Layout.target, height: Layout.target)
                .background(emphasized ? palette.accentFill : palette.surface, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    private func actionButton(_ title: String, icon: String, disabled: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon).font(.headline)
                .foregroundStyle(Color.white)
                .frame(maxWidth: .infinity, minHeight: 52)
                .padding(.horizontal, 8)
                .background(ApprovalPalette.action, in: Capsule())
        }
        .buttonStyle(.plain)
        .opacity(disabled ? 0.55 : 1)
        .disabled(disabled)
    }

    private func loading(_ title: String) -> some View {
        VStack(alignment: .center, spacing: 10) {
            ProgressView()
            Text(title).font(.subheadline).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, alignment: .center)
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var activity: some View {
        if let busy = model.busy { loading(busy) }
        if let notice = model.notice {
            Text(notice).font(.footnote).foregroundStyle(palette.secondary)
        }
    }

    private func go(to next: Route) {
        model.notice = nil
        now = Date()
        route = next
    }
}
