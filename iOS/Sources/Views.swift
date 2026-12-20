import SwiftUI
import UIKit

// MARK: App

@main
struct PhoneApp: App {
    init() {
        #if targetEnvironment(simulator)
        if AdminStore.demoMode { Demo.load() }
        #endif
    }

    var body: some Scene {
        WindowGroup { RootView() }
    }
}

/// The Mac app's 站点, on the phone: the list of accounts is the home page; 详情 pushes 概览 in from the right, and
/// an account in it (or 看详情 on a row) pushes that account's page. Back is the system's edge swipe.
struct RootView: View {
    @State private var nav = SiteNav.shared
    private var admin = AdminStore.shared
    @Environment(\.scenePhase) private var phase

    var body: some View {
        NavigationStack(path: $nav.path) {
            SitePage()
                .navigationDestination(for: SiteRoute.self) { route in
                    switch route {
                    case .overview: OverviewPage()
                    case .account(let name): AccountPage(name: name)
                    }
                }
        }
        .tint(Color.primary)
        .overlay(alignment: .bottom) { Toast(message: siteMessage) }
        .siteQuestions()
        // Read again every minute while on screen, as the Mac app does.
        .task(id: "\(phase == .active)\(admin.signedIn)") {
            guard phase == .active, admin.signedIn else { return }
            await RefreshClock.shared.run()
        }
    }
}

// MARK: Refresh

/// The minute everything is read on, as in the Mac app: while the app is in front and signed in, the first beat at
/// once. Pulling a page down or tapping the ring is a beat ahead of time: it reads everything and starts the minute again.
@Observable @MainActor
final class RefreshClock {
    static let shared = RefreshClock()
    static let interval: TimeInterval = 60

    /// When the next beat is due, while the clock runs.
    private(set) var next: Date?
    private(set) var busy = false
    /// Runs under way: one stopping as the next starts may end after it has begun.
    private var runs = 0

    /// Counts until cancelled.
    func run() async {
        runs += 1
        defer { runs -= 1; if runs == 0 { next = nil } }
        while !Task.isCancelled {
            if Date() >= (next ?? .distantPast) { await beat() }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Reads now. The minute is counted from the start of the beat, so beats stay a minute apart however long the
    /// reads take. `checks` reads the check records again in full too, as a refresh by hand does. Asked while a beat
    /// is under way, one more follows when it ends (with the records too if any of the asks wanted them).
    func beat(checks: Bool = false) async {
        guard !busy else { pending = (pending ?? false) || checks; return }
        busy = true
        defer { busy = false }
        var checks = checks
        while true {
            if runs > 0 { next = Date().addingTimeInterval(Self.interval) }
            await AdminStore.shared.refresh()
            if checks, AdminStore.shared.signedIn { await CheckStore.shared.load() }
            guard let again = pending else { break }
            pending = nil
            checks = again
        }
    }

    /// A beat asked for while one ran, and whether it wants the check records too.
    @ObservationIgnored private var pending: Bool?
}

/// The Mac app's refresh ring, after a page's title: what is left of the minute until the next refresh, emptying
/// clockwise; a short arc running round it while a read is under way. A tap refreshes now.
struct RefreshRing: View {
    private var clock = RefreshClock.shared
    private var admin = AdminStore.shared
    @State private var spin = false

    var body: some View {
        if admin.signedIn, let next = clock.next {
            Button { Task { await clock.beat(checks: true) } } label: {
                Group {
                    if clock.busy || admin.refreshing { spinner } else { countdown(next) }
                }
                .frame(width: 13 * zoom, height: 13 * zoom)
                .padding(10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(-10)
            .accessibilityLabel("刷新")
        }
    }

    private var spinner: some View {
        ZStack {
            Circle().stroke(Color.green.opacity(0.15), lineWidth: 1.5 * zoom)
            Circle().trim(from: 0, to: 0.28)
                .stroke(Color.green, style: StrokeStyle(lineWidth: 1.5 * zoom, lineCap: .round))
                .rotationEffect(.degrees(spin ? 270 : -90))
                .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spin)
        }
        .onAppear { spin = true }
        .onDisappear { spin = false }
    }

    private func countdown(_ next: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let left = max(0, min(1, next.timeIntervalSince(context.date) / RefreshClock.interval))
            ZStack {
                Circle().stroke(Color.green.opacity(0.15), lineWidth: 1.5 * zoom)
                Circle().trim(from: 1 - left, to: 1)
                    .stroke(Color.green, style: StrokeStyle(lineWidth: 1.5 * zoom, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.linear(duration: 1), value: left)
            }
            .accessibilityValue("\(Int((left * RefreshClock.interval).rounded())) 秒后自动刷新")
        }
    }
}

enum SiteRoute: Hashable { case overview, account(String) }

@Observable @MainActor
final class SiteNav {
    static let shared = SiteNav()
    var path: [SiteRoute] = []
    #if targetEnvironment(simulator)
    /// For screenshots: SWAPDECK_SCROLL=0…1 opens the pushed page that far down.
    let anchor = UnitPoint(x: 0.5, y: Double(ProcessInfo.processInfo.environment["SWAPDECK_SCROLL"] ?? "") ?? 0)
    #endif

    private init() {
        #if targetEnvironment(simulator)
        // For screenshots: SWAPDECK_PAGE=overview | account:<name> opens that page at launch.
        let page = ProcessInfo.processInfo.environment["SWAPDECK_PAGE"] ?? ""
        if page == "overview" { path = [.overview] }
        else if page.hasPrefix("account:") { path = [.overview, .account(String(page.dropFirst(8)))] }
        #endif
    }

    func overview() { path = [.overview] }

    func open(_ name: String) {
        if case .account(let open)? = path.last, open == name { return }
        path.append(.account(name))
    }

    /// Accounts whose records were deleted for good have no page left to show.
    func close(_ names: [String]) {
        path.removeAll { if case .account(let name) = $0 { return names.contains(name) } else { return false } }
    }
}

// MARK: Questions

/// What a menu anywhere asks before it acts: answered on the root, so it shows once whichever page asked.
@Observable @MainActor
final class SiteAsk {
    static let shared = SiteAsk()
    var signingIn = false
    var cleanup = false
    var delete: SiteAccount?
    var forget: [SiteAccount] = []
    var exported: Exported?

    struct Exported: Identifiable { let url: URL; var id: URL { url } }

    func export() {
        Task { if let url = await CheckStore.shared.exportCSV() { exported = Exported(url: url) } }
    }
}

private struct SiteQuestions: ViewModifier {
    @State private var ask = SiteAsk.shared

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $ask.signingIn) { LoginSheet() }
            .sheet(item: $ask.exported) { ShareSheet(items: [$0.url]).ignoresSafeArea() }
            .alert("清理检测用的分组和 Key？", isPresented: $ask.cleanup) {
                Button("清理", role: .destructive) { Task { await CheckStore.shared.removeServerKeys() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除服务器上名字以 \(AdminStore.prefix) 开头的分组和你名下同名的 Key，并把这些 Key 从这里去掉。检测记录和标记不受影响，下次检测会重新开通。")
            }
            .alert("从服务器删除「\(ask.delete?.label ?? "")」？",
                   isPresented: Binding(get: { ask.delete != nil }, set: { if !$0 { ask.delete = nil } }), presenting: ask.delete) { account in
                Button("删除", role: .destructive) { Task { await CheckStore.shared.deleteAccount(account) } }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("会在 \(API.site.host ?? "站点") 上删除这个上游账号，连同为检测它开的分组和 Key，并去掉这里的检测 Key。"
                     + "用户将不再经它请求，删除后不能恢复。检测记录和标记保留。")
            }
            .alert(ask.forget.count == 1 ? "彻底删除「\(ask.forget[0].label)」的记录？" : "彻底删除 \(ask.forget.count) 个已移除账号的记录？",
                   isPresented: Binding(get: { !ask.forget.isEmpty }, set: { if !$0 { ask.forget = [] } }), presenting: ask.forget) { accounts in
                Button("删除", role: .destructive) {
                    let names = accounts.map(\.name)
                    SiteNav.shared.close(names)
                    Task { await CheckStore.shared.forget(names) }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("会删掉服务器上为它留着的检测 Key、Ciallo 记录、指纹记录和标记，泳道图里也不再有它。")
            }
    }
}

extension View {
    func siteQuestions() -> some View { modifier(SiteQuestions()) }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController { UIActivityViewController(activityItems: items, applicationActivities: nil) }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

// MARK: Sign in

/// The site admin's sign-in, in the same ink card as the Mac app's.
struct LoginSheet: View {
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var tempToken: String?
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focus: Field?
    @Environment(\.dismiss) private var dismiss

    private enum Field { case email, password, code }

    private var ready: Bool {
        tempToken != nil ? code.trimmingCharacters(in: .whitespaces).count == 6 : !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(API.site.host ?? "站点").font(.site(11)).foregroundStyle(Palette.inkMuted)
            Text(tempToken != nil ? "两步验证" : "管理员登录").font(.site(16, .semibold)).padding(.top, 3)
            if tempToken == nil {
                field("用户名") {
                    TextField("", text: $email)
                        .textContentType(.username).keyboardType(.asciiCapable)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .focused($focus, equals: .email).submitLabel(.next)
                        .onSubmit { focus = .password }
                }
                field("密码") {
                    SecureField("", text: $password)
                        .textContentType(.password)
                        .focused($focus, equals: .password).submitLabel(.go)
                        .onSubmit(submit)
                }
            } else {
                field("验证码") {
                    TextField("", text: $code)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                        .focused($focus, equals: .code)
                        .onChange(of: code) { _, new in if new.count == 6 { submit() } }
                }
            }
            if let error {
                Text(error).font(.site(11.5)).foregroundStyle(Palette.alarm).padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 18) {
                if busy { ProgressView().tint(Palette.inkText) }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain).font(.site(12.5)).foregroundStyle(Palette.inkMuted)
                Button(action: submit) {
                    Text("登录")
                        .font(.site(12.5, .semibold)).foregroundStyle(Palette.ink)
                        .padding(.horizontal, 20).padding(.vertical, 8)
                        .background(Capsule().fill(Palette.inkText))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(!ready || busy)
                .opacity(!ready || busy ? 0.4 : 1)
            }
            .padding(.top, 24)
            Spacer(minLength: 0)
        }
        .foregroundStyle(Palette.inkText)
        .tint(Palette.inkText)
        .padding(.horizontal, 24).padding(.top, 26)
        .frame(maxWidth: .infinity, alignment: .leading)
        .presentationBackground(Palette.ink)
        .presentationDetents([.height(tempToken == nil ? 330 : 270)])
        .presentationCornerRadius(22)
        .animation(.snappy(duration: 0.22), value: tempToken)
        .animation(.snappy(duration: 0.22), value: error)
        .onAppear { focus = .email }
    }

    private func field<Input: View>(_ label: String, @ViewBuilder input: () -> Input) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.site(11)).foregroundStyle(Palette.inkMuted)
            input()
                .font(.site(13.5))
                .frame(minHeight: 26)
            Rectangle().fill(Palette.inkText.opacity(0.18)).frame(height: 1)
        }
        .padding(.top, 16)
    }

    private func submit() {
        guard ready, !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            let step = if let tempToken { await AdminStore.shared.signIn(tempToken: tempToken, code: code) }
                       else { await AdminStore.shared.signIn(account: email, password: password) }
            switch step {
            case .done: dismiss()
            case .needsCode(let temp): tempToken = temp; focus = .code
            case .failed(let message): error = message
            }
        }
    }
}

// MARK: Look

/// The phone draws the Mac app's sizes one step larger: it is held closer, but 10.5pt is still small on it.
/// Fonts, cells and buttons grow by this; the spacing around them stays the Mac app's.
let zoom: CGFloat = 1.1

extension Font {
    static func site(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font { .system(size: size * zoom, weight: weight) }
}

/// The Mac app's colours, light and dark.
enum Palette {
    static let window = Color(light: 0xECECEE, dark: 0x1B1B1D)
    static let ink = Color(light: 0x0E0F12, dark: 0xF2F2F4)
    static let inkText = Color(light: 0xF3F4F6, dark: 0x111214)
    static let inkMuted = Color(light: 0x9BA0AA, dark: 0x6E727A)
    static let back = Color(light: 0xFFFFFF, dark: 0x2A2A2D)
    static let backDeep = Color(light: 0xF6F6F7, dark: 0x242427)
    static let link = Color(light: 0x2F6BFF, dark: 0x5B8CFF)
    static let warn = Color(light: 0xF08A24, dark: 0xF5A04A)
    static let alarm = Color(light: 0xE5484D, dark: 0xFF6A5C)
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        func ui(_ hex: UInt32) -> UIColor {
            UIColor(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? ui(dark) : ui(light) })
    }
}

/// What the last action left to say, shown briefly at the bottom.
@MainActor var siteMessage: String? { CheckStore.shared.message ?? AdminStore.shared.message }

struct Toast: View {
    let message: String?
    @State private var shown: String?

    var body: some View {
        Group {
            if let shown {
                Text(shown)
                    .font(.site(12))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    .padding(.horizontal, 20).padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { self.shown = nil } }
            }
        }
        .task(id: message) {
            guard let message else { withAnimation(.easeIn(duration: 0.25)) { shown = nil }; return }
            withAnimation(.easeOut(duration: 0.2)) { shown = message }
            try? await Task.sleep(for: .seconds(6))
            withAnimation(.easeIn(duration: 0.25)) { if shown == message { shown = nil } }
        }
    }
}
