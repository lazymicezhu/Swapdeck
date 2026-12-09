import SwiftUI
import Charts

// MARK: App

@main
struct PhoneApp: App {
    var body: some Scene {
        WindowGroup { RootView() }
    }
}

enum Tab: Hashable { case accounts, users, requests }

struct RootView: View {
    @State private var store = Store.shared
    @State private var tab = RootView.firstTab
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if store.signedIn {
                TabView(selection: $tab) {
                    AccountsView().tabItem { Label("账号", systemImage: "rectangle.stack") }.tag(Tab.accounts)
                    UsersView(tab: $tab).tabItem { Label("用户", systemImage: "person") }.tag(Tab.users)
                    RequestsView().tabItem { Label("请求", systemImage: "list.bullet") }.tag(Tab.requests)
                }
                .tint(.primary)
                // Read again every minute while on screen, as the recorder does.
                .task(id: phase) {
                    guard phase == .active else { return }
                    while !Task.isCancelled {
                        await store.refresh()
                        try? await Task.sleep(for: .seconds(60))
                    }
                }
            } else {
                LoginView()
            }
        }
    }
}

#if targetEnvironment(simulator)
// For screenshots in the simulator: SWAPDECK_PAGE=users | requests | account:<id> at launch.
private let launchPage = ProcessInfo.processInfo.environment["SWAPDECK_PAGE"] ?? ""
extension RootView {
    static var firstTab: Tab { launchPage == "users" ? .users : launchPage == "requests" ? .requests : .accounts }
}
extension AccountsView {
    static var firstPath: [Int] { launchPage.hasPrefix("account:") ? [Int(launchPage.dropFirst(8))].compactMap { $0 } : [] }
}
#else
extension RootView { static var firstTab: Tab { .accounts } }
extension AccountsView { static var firstPath: [Int] { [] } }
#endif

// MARK: Accounts

struct AccountsView: View {
    @State private var store = Store.shared
    @State private var path = AccountsView.firstPath

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(store.accounts) { account in
                        NavigationLink(value: account.id) { AccountRow(account: account) }
                    }
                } header: {
                    Text(summary).textCase(nil)
                } footer: {
                    if let note = store.note { Text(note).foregroundStyle(Palette.warn) }
                    else if store.recorderFailures >= 3 { Text("服务器记录器已连续 \(store.recorderFailures) 次没读到额度").foregroundStyle(Palette.warn) }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if store.accounts.isEmpty {
                    if store.loading { ProgressView() }
                    else { ContentUnavailableView("没有账号", systemImage: "rectangle.stack", description: Text(store.note ?? "下拉刷新")) }
                }
            }
            .navigationTitle("账号")
            .navigationDestination(for: Int.self) { AccountDetailView(id: $0) }
            .refreshable { await store.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if let email = store.email { Text(API.shortName(email)) }
                        Button("退出登录", role: .destructive) { store.signOut() }
                    } label: { Image(systemName: "person.crop.circle") }
                }
            }
        }
    }

    private var summary: String {
        var parts = ["\(store.accounts.count) 个"]
        let today = store.accounts.compactMap(\.todayCost).reduce(0, +)
        parts.append("今日 " + Format.money(today))
        if let polled = store.recorderPolled { parts.append("记录器 " + Format.ago(polled)) }
        return parts.joined(separator: " · ")
    }
}

struct AccountRow: View {
    let account: Account

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Text(account.title).font(.body.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(account.state == .paused || account.state == .off ? .secondary : .primary)
                Text(tag.text).font(.caption).foregroundStyle(tag.tint ?? .secondary).lineLimit(1)
                Spacer(minLength: 0)
            }
            VStack(spacing: 5) {
                QuotaBar(name: "5h", window: account.fiveHour, dim: dim)
                QuotaBar(name: "7d", window: account.sevenDay, dim: dim)
            }
        }
        .padding(.vertical, 4)
    }

    private var dim: Bool { account.state == .paused || account.state == .off }

    private var tag: (text: String, tint: Color?) {
        switch account.state {
        case .failed: ("出错", Palette.alarm)
        case .limited(let until): ("限流到 " + Format.clock(until), Palette.warn)
        case .paused: ("已暂停调度", nil)
        case .off: ("已停用", nil)
        case .fine: (account.planName ?? "", nil)
        }
    }
}

struct QuotaBar: View {
    let name: String
    let window: QuotaWindow?
    var dim = false

    var body: some View {
        HStack(spacing: 8) {
            Text(name).font(.caption2).foregroundStyle(.secondary).frame(width: 20, alignment: .leading)
            Capsule().fill(Color.primary.opacity(0.08)).frame(height: 4)
                .overlay(alignment: .leading) {
                    GeometryReader { g in
                        Capsule().fill(Color.primary.opacity(dim ? 0.3 : 1))
                            .frame(width: g.size.width * min(1, max(0, (window?.pct ?? 0) / 100)))
                    }
                }
            Text(window.map { Format.percent($0.pct) } ?? "—")
                .font(.caption.weight(.medium)).monospacedDigit()
                .foregroundStyle(window.map { Palette.heat($0.pct) } ?? .secondary)
                .frame(width: 40, alignment: .trailing)
        }
    }
}

// MARK: Account detail

struct AccountDetailView: View {
    let id: Int
    @State private var store = Store.shared
    @State private var working = false
    @State private var problem: String?
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let account = store.account(id) {
            content(account)
        } else {
            ContentUnavailableView("服务器上已经没有这个账号", systemImage: "rectangle.stack")
        }
    }

    private func content(_ account: Account) -> some View {
        List {
            Section {
                LabeledContent("5 小时", value: windowText(account.fiveHour))
                LabeledContent("7 天", value: windowText(account.sevenDay))
                HistoryChart(readings: store.history[account.id] ?? [])
            } header: {
                Text(subtitle(account)).textCase(nil)
            }

            if account.state == .failed, !account.error.isEmpty {
                Section("错误") { Text(account.error).font(.footnote).foregroundStyle(Palette.alarm) }
            }

            Section("今日") {
                LabeledContent("请求", value: account.todayRequests.map(String.init) ?? "—")
                LabeledContent("Token", value: account.todayTokens.map(Format.tokens) ?? "—")
                LabeledContent("费用", value: account.todayCost.map(Format.money) ?? "—")
                LabeledContent("最近使用", value: account.lastUsed.map(Format.ago) ?? "—")
            }

            Section {
                Toggle("参与调度", isOn: Binding(get: { account.schedulable }, set: { on in
                    act { await store.setSchedulable(account.id, on) }
                }))
                .tint(Color(UIColor.systemGreen))
                .disabled(working)
                if account.state == .failed {
                    Button("清除错误") { act { await store.clearError(account.id) } }.disabled(working)
                }
                if case .limited = account.state {
                    Button("解除限流") { act { await store.clearRateLimit(account.id) } }.disabled(working)
                }
                Button("从服务器删除…", role: .destructive) { confirmDelete = true }
                    .frame(maxWidth: .infinity).disabled(working)
            } header: {
                Text("管理")
            } footer: {
                Text("暂停调度后不再给这个账号分配新请求，额度和记录不变。")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(account.title)
        .refreshable { await store.refresh() }
        .confirmationDialog("从服务器删除「\(account.label)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                act {
                    let error = await store.delete(account)
                    if error == nil { dismiss() }
                    return error
                }
            }
        } message: {
            Text("会在 \(API.site.host ?? "站点") 上删除这个上游账号，连同为检测它开的分组和 Key。用户将不再经它请求，删除后不能恢复。")
        }
        .alert("没有完成", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("好") {}
        } message: { Text(problem ?? "") }
        .overlay { if working { ProgressView().controlSize(.large) } }
    }

    private func act(_ work: @escaping () async -> String?) {
        working = true
        Task {
            problem = await work()
            working = false
        }
    }

    private func subtitle(_ account: Account) -> String {
        var parts: [String] = []
        if let email = account.email, email != account.title { parts.append(email) }
        if let plan = account.planName { parts.append("ChatGPT " + plan) }
        if let end = account.expires { parts.append("订阅到 " + Format.day(end)) }
        if account.platform != "openai", !account.platform.isEmpty { parts.append(account.platform) }
        return parts.joined(separator: " · ")
    }

    private func windowText(_ window: QuotaWindow?) -> String {
        guard let window else { return "—" }
        guard let reset = window.reset, reset > Date() else { return Format.percent(window.pct) }
        return Format.percent(window.pct) + " · " + Format.reset(reset)
    }
}

struct HistoryChart: View {
    let readings: [Reading]

    private struct Point: Identifiable { var id: String; var time: Date; var value: Double; var series: String }

    private var points: [Point] {
        let start = Date().addingTimeInterval(-7 * 86400)
        var out: [Point] = []
        for r in readings where r.time >= start {
            if let v = r.fiveHour { out.append(Point(id: "5-\(r.time.timeIntervalSince1970)", time: r.time, value: v, series: "5 小时")) }
            if let v = r.sevenDay { out.append(Point(id: "7-\(r.time.timeIntervalSince1970)", time: r.time, value: v, series: "7 天")) }
        }
        return out
    }

    /// From the first reading when the recorder has less than 7 days, so a young history is not squeezed to the right.
    private var start: Date {
        let week = Date().addingTimeInterval(-7 * 86400)
        return max(week, points.map(\.time).min() ?? week)
    }

    private var span: String {
        let days = -start.timeIntervalSinceNow / 86400
        if days >= 6.9 { return "近 7 天" }
        return days < 1 ? "近 \(max(1, Int(days * 24))) 小时" : "近 \(Int(days.rounded())) 天"
    }

    var body: some View {
        let points = points
        VStack(spacing: 6) {
            if points.isEmpty {
                Text("服务器记录器还没有这个账号近 7 天的读数").font(.footnote).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                Chart(points) { p in
                    LineMark(x: .value("时间", p.time), y: .value("额度", p.value), series: .value("窗口", p.series))
                        .interpolationMethod(.stepEnd)
                        .lineStyle(StrokeStyle(lineWidth: 1.6))
                        .foregroundStyle(by: .value("窗口", p.series))
                }
                .chartForegroundStyleScale(["5 小时": Color.primary, "7 天": Color.primary.opacity(0.3)])
                .chartLegend(.hidden)
                .chartYScale(domain: 0...100)
                .chartXScale(domain: start...Date())
                .chartXAxis(.hidden)
                .chartYAxis {
                    AxisMarks(values: [0, 50, 100]) { _ in AxisGridLine().foregroundStyle(Color.primary.opacity(0.06)) }
                }
                .frame(height: 84)
            }
            HStack(spacing: 12) {
                legend("5 小时", Color.primary)
                legend("7 天", Color.primary.opacity(0.3))
                Spacer()
                Text(span)
            }
            .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
    }

    private func legend(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 4) { Capsule().fill(color).frame(width: 12, height: 2); Text(name) }
    }
}

// MARK: Users

struct UsersView: View {
    @Binding var tab: Tab
    @State private var store = Store.shared

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("范围", selection: $store.rankDays) {
                        Text("今日").tag(1); Text("7 天").tag(7); Text("30 天").tag(30)
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets()).listRowBackground(Color.clear)
                }
                Section {
                    ForEach(store.ranking) { user in
                        HStack {
                            Text(user.name).lineLimit(1)
                            Spacer()
                            Text("\(user.requests) 次 · ").foregroundStyle(.secondary).monospacedDigit()
                                + Text(Format.money(user.cost)).fontWeight(.semibold).monospacedDigit()
                        }
                    }
                    if store.ranking.isEmpty { Text("这段时间没有人用").foregroundStyle(.secondary) }
                } header: {
                    Text(totals).textCase(nil)
                }
                Section {
                    ForEach(store.recent.prefix(5)) { RequestCell(row: $0) }
                    Button("全部请求") { tab = .requests }
                } header: { Text("最近请求") }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("用户")
            .refreshable { await store.refresh() }
        }
    }

    private var totals: String {
        let cost = store.ranking.reduce(0) { $0 + $1.cost }, count = store.ranking.reduce(0) { $0 + $1.requests }
        return "\(store.ranking.count) 个用户 · \(count) 次请求 · \(Format.money(cost))"
    }
}

struct RequestsView: View {
    @State private var store = Store.shared

    var body: some View {
        NavigationStack {
            List {
                ForEach(store.recent) { RequestCell(row: $0) }
            }
            .listStyle(.insetGrouped)
            .overlay { if store.recent.isEmpty, !store.loading { ContentUnavailableView("还没有请求", systemImage: "list.bullet") } }
            .navigationTitle("最近请求")
            .refreshable { await store.refresh() }
        }
    }
}

struct RequestCell: View {
    let row: RequestRow

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                Text(row.user).fontWeight(.semibold).lineLimit(1)
                Text(row.model).font(.footnote).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                Text(Format.money(row.cost)).monospacedDigit()
            }
            Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
        }
    }

    private var detail: String {
        var parts = [Format.time(row.at), "\(Format.tokens(row.input)) → \(Format.tokens(row.output))"]
        if let account = Store.shared.account(row.accountID) { parts.append(account.title) }
        return parts.joined(separator: " · ")
    }
}

// MARK: Sign-in

struct LoginView: View {
    @State private var store = Store.shared
    @State private var account = ""
    @State private var password = ""
    @State private var code = ""
    @State private var tempToken: String?
    @State private var working = false
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if tempToken == nil {
                        TextField("邮箱或用户名", text: $account)
                            .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                        SecureField("密码", text: $password).textContentType(.password)
                    } else {
                        TextField("两步验证码", text: $code).keyboardType(.numberPad).textContentType(.oneTimeCode)
                    }
                } header: {
                    Text("用 \(API.site.host ?? "站点") 的管理员账号登录").textCase(nil)
                } footer: {
                    if let problem = problem ?? store.note { Text(problem).foregroundStyle(Palette.alarm) }
                }
                Section {
                    Button {
                        submit()
                    } label: {
                        HStack { Spacer(); if working { ProgressView() } else { Text(tempToken == nil ? "登录" : "验证").fontWeight(.semibold) }; Spacer() }
                    }
                    .disabled(working || (tempToken == nil ? account.isEmpty || password.isEmpty : code.count < 6))
                    if tempToken != nil { Button("返回") { tempToken = nil; code = "" } }
                }
            }
            .navigationTitle("切号")
        }
    }

    private func submit() {
        working = true; problem = nil
        Task {
            let step = if let tempToken { await store.signIn(tempToken: tempToken, code: code) }
                       else { await store.signIn(account: account, password: password) }
            working = false
            switch step {
            case .done: password = ""; code = ""; tempToken = nil
            case .needsCode(let temp): tempToken = temp
            case .failed(let message): problem = message
            }
        }
    }
}

// MARK: Look

enum Palette {
    static let warn = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: 0xF5A04A) : UIColor(rgb: 0xE07B14) })
    static let alarm = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(rgb: 0xFF6A5C) : UIColor(rgb: 0xE5484D) })

    /// Orange from 80%, red from 95%.
    static func heat(_ pct: Double) -> Color { pct >= 95 ? alarm : pct >= 80 ? warn : .primary }
}

extension UIColor {
    convenience init(rgb: Int) {
        self.init(red: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }
}

enum Format {
    private static let zh = Locale(identifier: "zh_Hans_CN")

    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func money(_ value: Double) -> String {
        value != 0 && abs(value) < 1 ? String(format: "$%.3f", value) : String(format: "$%.2f", value)
    }

    static func tokens(_ value: Int) -> String {
        switch value {
        case 1_000_000...: String(format: "%.1fM", Double(value) / 1_000_000)
        case 1_000...: String(format: "%.1fk", Double(value) / 1_000)
        default: String(value)
        }
    }

    static func clock(_ date: Date) -> String { formatted(date, "HH:mm") }
    static func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? formatted(date, "HH:mm:ss") : formatted(date, "M/d HH:mm")
    }
    static func day(_ date: Date) -> String { formatted(date, "M 月 d 日") }

    /// Within a day: how long until; later: the weekday and time.
    static func reset(_ date: Date) -> String {
        let left = date.timeIntervalSinceNow
        if left < 86400 {
            let minutes = Int(left / 60)
            return String(format: "%d:%02d 后重置", minutes / 60, minutes % 60)
        }
        return formatted(date, "EEE HH:mm") + " 重置"
    }

    static func ago(_ date: Date) -> String {
        let seconds = -date.timeIntervalSinceNow
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(Int(seconds / 60)) 分钟前" }
        if seconds < 86400 { return "\(Int(seconds / 3600)) 小时前" }
        return "\(Int(seconds / 86400)) 天前"
    }

    private static func formatted(_ date: Date, _ format: String) -> String {
        let f = DateFormatter(); f.locale = zh; f.dateFormat = format
        return f.string(from: date)
    }
}
