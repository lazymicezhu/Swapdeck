import SwiftUI

/// 概览, pushed in from 站点's 详情: the Mac app's overview pane, top to bottom in the same order — the site's
/// numbers, the server, the money left in the pool, every account side by side, the check lanes, who used it,
/// and the latest requests. Tables too wide for the phone keep their columns as two lines per row.
struct OverviewPage: View {
    private var admin = AdminStore.shared

    var body: some View {
        let all = SiteAccount.all
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PageTitle(title: "概览", note: admin.refreshedAt == nil ? (admin.signedIn ? "读取中…" : "还没有连接服务器") : nil, ring: true)
                if admin.signedIn {
                    OverviewFigures().padding(.top, 22)
                    OverviewServer().padding(.top, 24)
                    PoolPanel().padding(.top, 24)
                }
                if !all.isEmpty {
                    OverviewAccounts(all: all).padding(.top, 24)
                    CheckLanes(accounts: all.filter(\.checkable)).padding(.top, 24)
                }
                if admin.signedIn {
                    OverviewUsers().padding(.top, 24)
                    if !admin.recent.isEmpty { OverviewRequests().padding(.top, 24) }
                } else if all.isEmpty {
                    SiteEmpty().padding(.top, 24)
                }
            }
            .padding(.horizontal, 18).padding(.top, 4).padding(.bottom, 44)
        }
        .sitePage("概览")
    }
}

// MARK: Pushed pages

/// A pushed page's heading, as the Mac app draws it inside the pane; the bar above it keeps only the back.
/// `ring` puts the refresh ring after the title.
struct PageTitle<Trailing: View>: View {
    let title: String
    var note: String? = nil
    var ring = false
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 9) {
                    Text(title).font(.site(20, .semibold)).tracking(-0.2).lineLimit(2)
                    if ring { RefreshRing() }
                }
                if let note { Text(note).font(.site(11)).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            trailing
        }
        .padding(.horizontal, 2)
    }
}

extension PageTitle where Trailing == EmptyView {
    init(title: String, note: String? = nil, ring: Bool = false) { self.init(title: title, note: note, ring: ring) { EmptyView() } }
}

private struct SitePageChrome: ViewModifier {
    let title: String

    func body(content: Content) -> some View {
        content
            .scrollIndicators(.never)
            #if targetEnvironment(simulator)
            .defaultScrollAnchor(SiteNav.shared.anchor)
            #endif
            .background(Palette.window)
            .refreshable { await RefreshClock.shared.beat(checks: true) }
            // The title names the page for the next one's back button; the page draws its own heading.
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .principal) { Text("") } }
            .toolbar(.visible, for: .navigationBar)
            .toolbarBackground(Palette.window, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
    }
}

extension View {
    /// What every page pushed over 站点 shares: the window's grey, pull to refresh, a bar with only the back in it.
    func sitePage(_ title: String) -> some View { modifier(SitePageChrome(title: title)) }
}

/// A row that opens something: the sheet's white, a shade darker while pressed.
struct RowPress: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(configuration.isPressed ? Palette.backDeep : Palette.back)
            .contentShape(Rectangle())
    }
}

// MARK: Figures

private struct OverviewFigures: View {
    private var admin = AdminStore.shared

    var body: some View {
        let o = admin.overview
        let inUse = admin.accounts.compactMap(\.inUse).reduce(0, +), capacity = admin.accounts.compactMap(\.capacity).reduce(0, +)
        let cost = admin.accounts.compactMap(\.todayCost).reduce(0, +), count = admin.accounts.compactMap(\.todayRequests).reduce(0, +)
        let loaded = admin.refreshedAt != nil
        func seconds(_ ms: Int?) -> String? { ms.map { String(format: "%.1f", Double($0) / 1000) } }
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .topLeading), count: 3),
                         alignment: .leading, spacing: 18) {
            BigFigure(value: capacity > 0 ? "\(inUse)" : "—", unit: capacity > 0 ? "/\(capacity)" : "", label: "并发")
            BigFigure(value: loaded ? Fmt.usd(cost) : "—", unit: "", label: loaded ? "今日 · \(count.formatted()) 次" : "今日")
            BigFigure(value: o?.qps.map { String(format: "%.1f", $0) } ?? "—", unit: "",
                      label: o?.qpsPeak.map { String(format: "QPS · 峰值 %.1f", $0) } ?? "QPS")
            BigFigure(value: seconds(o?.ttftP50) ?? "—", unit: o?.ttftP50 == nil ? "" : "s", label: "首字 · 中位")
            BigFigure(value: seconds(o?.durationP50) ?? "—", unit: o?.durationP50 == nil ? "" : "s", label: "耗时 · 中位")
        }
        .padding(.horizontal, 2)
    }
}

/// One of the site's numbers, a size up from the list's.
struct BigFigure: View {
    let value: String
    let unit: String
    let label: String
    var tint: Color? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value).font(.site(22, .semibold)).tracking(-0.4).foregroundStyle(tint ?? Color.primary)
                if !unit.isEmpty { Text(unit).font(.site(12, .medium)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.site(10.5)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: Server

private struct OverviewServer: View {
    private var admin = AdminStore.shared

    var body: some View {
        let o = admin.overview
        func ok(_ value: Bool?) -> (String, Color?) { value == nil ? ("—", nil) : value! ? ("正常", nil) : ("异常", Palette.alarm) }
        // Four to a row leave the memory cell room for its share only; the sizes are there when the share is not.
        let memory = o?.memoryPercent.map { "\(Int($0.rounded()))%" }
            ?? o?.memoryUsedMB.map { String(format: "%.1f GB", Double($0) / 1024) } ?? "—"
        let cells: [(String, String, Color?)] = [
            ("CPU", o?.cpu.map { "\(Int($0.rounded()))%" } ?? "—", (o?.cpu ?? 0) >= 90 ? Palette.warn : nil),
            ("内存", memory, (o?.memoryPercent ?? 0) >= 90 ? Palette.warn : nil),
            ("数据库", ok(o?.dbOK).0, ok(o?.dbOK).1),
            ("Redis", ok(o?.redisOK).0, ok(o?.redisOK).1),
            ("健康分", o?.healthScore.map(String.init) ?? "—", (o?.healthScore ?? 100) < 60 ? Palette.warn : nil),
            ("排队", o?.queueDepth.map(String.init) ?? "—", (o?.queueDepth ?? 0) > 0 ? Palette.warn : nil),
            ("近 1 小时", o?.requests.map { "\($0.formatted()) 次" } ?? "—", nil),
            ("tokens", o?.tokens.map { TokenFmt.count(Double($0)) } ?? "—", nil),
        ]
        return VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "服务器", note: admin.overviewNote)
            SiteSheet {
                row(cells[0..<4])
                Hairline()
                row(cells[4..<8])
            }
        }
    }

    private func row(_ cells: ArraySlice<(String, String, Color?)>) -> some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 0, alignment: .leading), count: 4), spacing: 0) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                VStack(alignment: .leading, spacing: 4) {
                    Text(cell.0).font(.site(10.5)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    Text(cell.1).font(.site(13, .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(cell.2 ?? Color.primary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 11)
            }
        }
    }
}

// MARK: Accounts

/// Every account side by side: how much is used, when it resets, when the subscription ends. Tap one for its page.
private struct OverviewAccounts: View {
    let all: [SiteAccount]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "账号") { Text("今日") }
            SiteSheet {
                ForEach(Array(all.enumerated()), id: \.element.id) { index, account in
                    if index > 0 { Hairline() }
                    Button { SiteNav.shared.open(account.name) } label: { AccountLine(account: account) }
                        .buttonStyle(RowPress())
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .contextMenu { SiteAccountMenu(account: account) }
                }
            }
        }
    }
}

/// An account in 概览's table, its five columns as lines: the name and today's spend, the subscription's end and
/// today's requests, then each window with when it resets.
private struct AccountLine: View {
    let account: SiteAccount

    var body: some View {
        let dim = account.idle ? 0.4 : 1.0
        let due = due
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 7) {
                VerdictDot(account: account, slot: .group)
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(account.label).font(.site(12.5, .semibold))
                        if !account.mail.isEmpty { Text(account.mail).font(.site(10.5)).foregroundStyle(.secondary) }
                    }
                    Text(account.label).font(.site(12.5, .semibold)).truncationMode(.middle)
                }
                .lineLimit(1)
                .opacity(dim)
                Spacer(minLength: 8)
                Text(account.server?.todayCost.map(Fmt.usd) ?? "—").font(.site(12, .medium)).fixedSize()
            }
            HStack(spacing: 7) {
                VerdictDot(account: account, slot: .verdict)
                Text(due.text).font(.site(10.5)).foregroundStyle(due.tint ?? Color.secondary).lineLimit(1)
                Spacer(minLength: 8)
                Text(account.server?.todayRequests.map { "\($0.formatted()) 次" } ?? "").font(.site(10.5)).foregroundStyle(.secondary).fixedSize()
            }
            if let server = account.server {
                VStack(alignment: .leading, spacing: 5) {
                    window("5h", server.fiveHour)
                    window("7d", server.sevenDay)
                }
                .padding(.top, 6).padding(.leading, 13)
                .opacity(dim)
            }
        }
        .monospacedDigit()
        .foregroundStyle(Color.primary)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// The subscription's last day and how far off it is; what is wrong instead, when something is.
    private var due: (text: String, tint: Color?) {
        switch account.state {
        case .fine, .paused:
            guard let end = account.expires else { return (account.plan ?? "—", nil) }
            let rest = end < Date() ? "已过期" : "还有 \(max(0, Int(end.timeIntervalSinceNow / 86400))) 天"
            return ("\(SiteText.day(end)) · \(rest)", account.expiryTint)
        default:
            return account.line
        }
    }

    private func window(_ tag: String, _ window: ServerWindow?) -> some View {
        HStack(spacing: 10) {
            QuotaLine(tag: tag, window: window).frame(width: 111 * zoom, alignment: .leading)
            Text(window.map { w in w.resetsAt.flatMap { $0 > Date() ? "\(ResetText.countdown(to: $0))后重置" : nil } ?? "未计时" } ?? "")
                .font(.site(10.5)).foregroundStyle(.secondary).lineLimit(1)
        }
    }
}

// MARK: Users

private struct OverviewUsers: View {
    @Bindable private var admin = AdminStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "用户", note: admin.ranking.isEmpty ? nil : "\(admin.ranking.count) 人 · \(Fmt.usd(admin.rankingCost)) · \(admin.rankingRequests.formatted()) 次") {
                SiteChoice(options: [(1, "今日"), (7, "7 天"), (30, "30 天")], selection: $admin.rankDays)
            }
            if let note = admin.usersNote {
                Text(note).font(.site(11)).foregroundStyle(Palette.warn).padding(.horizontal, 2).padding(.bottom, 6)
            }
            SiteSheet {
                if admin.ranking.isEmpty {
                    Text(admin.usersNote == nil ? "这段时间没人用过" : "读不到用户").font(.site(11.5)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 11)
                } else {
                    let top = admin.ranking.first?.cost ?? 0
                    ForEach(Array(admin.ranking.enumerated()), id: \.element.id) { index, user in
                        if index > 0 { Hairline() }
                        UserLine(rank: index + 1, user: user, share: top > 0 ? user.cost / top : 0)
                            .contextMenu {
                                if !user.email.isEmpty {
                                    Button("拷贝邮箱", systemImage: "doc.on.doc") { UIPasteboard.general.string = user.email }
                                }
                            }
                    }
                }
            }
        }
    }
}

private struct UserLine: View {
    let rank: Int
    let user: ServerUserRank
    let share: Double

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(rank)").font(.site(11)).foregroundStyle(.tertiary).frame(width: 16, alignment: .trailing).padding(.top, 1)
            VStack(alignment: .leading, spacing: 5) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(user.display).font(.site(12, .medium)).lineLimit(1).fixedSize()
                    if !user.username.isEmpty, !user.email.isEmpty {
                        Text(user.email).font(.site(11)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    }
                    Spacer(minLength: 6)
                    Text(Fmt.usd(user.cost)).font(.site(12, .semibold)).fixedSize()
                }
                HStack(spacing: 8) {
                    Text("\(user.requests.formatted()) 次 · \(TokenFmt.count(Double(user.tokens)))").font(.site(11)).foregroundStyle(.secondary).lineLimit(1)
                    Spacer(minLength: 6)
                    Share(fraction: share).frame(width: 70)
                }
            }
        }
        .monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Palette.back)
    }
}

/// A user's share of the top spender, as a hairline.
struct Share: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.07))
                Capsule().fill(Color.primary.opacity(0.55)).frame(width: max(geo.size.width * min(1, fraction), 2))
            }
        }
        .frame(height: 3)
    }
}

// MARK: Requests

private struct OverviewRequests: View {
    private var admin = AdminStore.shared

    var body: some View {
        let names = Dictionary(admin.accounts.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        return VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "最近请求", note: "\(admin.recent.count) 条")
            SiteSheet {
                ForEach(Array(admin.recent.enumerated()), id: \.element.id) { index, request in
                    if index > 0 { Hairline() }
                    RequestLine(request: request, account: names[request.accountID] ?? "#\(request.accountID)")
                }
            }
        }
    }
}

/// A request as two lines: when, who, through which account, what it cost; then the model, its tokens, how long.
private struct RequestLine: View {
    let request: ServerRequest
    let account: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(request.at.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)))
                    .foregroundStyle(.secondary).fixedSize()
                Text(request.user).fontWeight(.medium).lineLimit(1).fixedSize()
                Text(account).lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .leading)
                Text(Fmt.cost(request.cost)).fontWeight(.semibold).fixedSize()
            }
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(request.model).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .frame(width: 112 * zoom, alignment: .leading)
                TokenFlow(input: request.input, output: request.output, cached: request.cached)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(request.durationMs.map { String(format: "%.1fs", Double($0) / 1000) } ?? "—").foregroundStyle(.secondary).fixedSize()
            }
        }
        .font(.site(11.5)).monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(Palette.back)
        .contextMenu {
            Text("输入 \(request.input.formatted()) · 输出 \(request.output.formatted()) · 缓存 \(request.cached.formatted())")
        }
    }
}

/// A request's tokens in one line: in, out, and what was read from the cache (the context it carried).
struct TokenFlow: View {
    let input: Int
    let output: Int
    let cached: Int

    /// Rounded, for reading at a glance: 6,301 → 6.3k, 105,912 → 105.9k.
    static func short(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1000 { return String(format: "%.1fk", Double(n) / 1000) }
        return "\(n)"
    }

    var body: some View {
        HStack(spacing: 8) {
            part("arrow.down", Self.short(input), Color(red: 0.16, green: 0.66, blue: 0.36))
            part("arrow.up", Self.short(output), Color(red: 0.55, green: 0.36, blue: 0.96))
            if cached > 0 { part("archivebox", Self.short(cached), Color(red: 0.13, green: 0.47, blue: 0.85), tinted: true) }
        }
        .font(.site(11)).monospacedDigit().lineLimit(1).fixedSize()
    }

    private func part(_ symbol: String, _ text: String, _ tint: Color, tinted: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9 * zoom, weight: .semibold)).foregroundStyle(tint)
            Text(text).foregroundStyle(tinted ? tint : Color.primary)
        }
    }
}

// MARK: Numbers

enum Fmt {
    /// Cut to cents, not rounded, so it never shows more than there is.
    static func usd(_ value: Double) -> String {
        "$" + ((value * 100).rounded(.down) / 100).formatted(.number.precision(.fractionLength(2)).grouping(.automatic))
    }
    /// A request's cost: cents from a dollar up, four places under it.
    static func cost(_ value: Double) -> String {
        "$" + value.formatted(.number.precision(.fractionLength(value >= 1 ? 2 : 4)))
    }
}

enum TokenFmt {
    /// 8,312 → 8,312; 1,240,000 → 124 万; 312,000,000 → 3.12 亿.
    static func count(_ n: Double) -> String {
        if n >= 1e8 { return String(format: "%.2f 亿", n / 1e8) }
        if n >= 1e4 { return (n / 1e4).formatted(.number.precision(.fractionLength(0)).grouping(.automatic)) + " 万" }
        return n.formatted(.number.precision(.fractionLength(0)))
    }
}
