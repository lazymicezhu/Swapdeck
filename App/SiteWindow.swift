import SwiftUI
import AppKit
import Observation

/// 站点详情 (Dev edition): the main window widened to the right of the 站点 list, opened with its 详情 and closed
/// again with 收起, with room for what the list leaves out — the server's load, who used what, every request, and
/// for each account when its windows reset, its subscription, and all of its checks. The list stays as it is and
/// picks: a row opens that account here, the same row again goes back to 概览. Every account looks alike.
@MainActor
final class SiteWindow {
    static let shared = SiteWindow()

    /// Widens the main window onto one account, or onto 概览 when `account` is nil.
    func show(_ account: String? = nil) {
        SiteSelection.shared.account = account
        // The pane is laid out first, then the window opens out over it.
        withAnimation(.easeOut(duration: 0.14)) { SiteSelection.shared.expanded = true }
        WindowManager.shared.showMain()
    }

    /// Back to the list alone: the window closes in over the pane, and only then is the pane let go.
    func close() {
        WindowManager.shared.setExpanded(false) {
            withAnimation(.easeOut(duration: 0.14)) { SiteSelection.shared.expanded = false }
        }
    }

    /// `-site.window overview` opens it on 概览 at launch, `-site.window 2` on the third account once they are read.
    func openFromArguments() {
        guard AdminStore.available, let value = UserDefaults.standard.string(forKey: "site.window") else { return }
        SiteSelection.shared.pending = Int(value)
        show()
    }
}

@Observable @MainActor
final class SiteSelection {
    static let shared = SiteSelection()
    /// By name; nil is 概览.
    var account: String?
    var pending: Int?
    /// The main window is widened and showing 详情.
    var expanded = false
    /// Goes up each time the 站点 tab is clicked while already shown: the page folds its open rows away.
    var foldTick = 0
}

struct SiteDetailView: View {
    @State private var signingIn = false
    @State private var confirmCleanup = false
    private var selection = SiteSelection.shared
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared

    var body: some View {
        let all = SiteAccount.all
        HStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.07)).frame(width: 1)
            ScrollView {
                Group {
                    if let name = selection.account, let account = all.first(where: { $0.name == name }) ?? SiteAccount.removed.first(where: { $0.name == name }) {
                        VStack(alignment: .leading, spacing: 10) {
                            Button { selection.account = nil } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "chevron.left").font(.system(size: 9, weight: .semibold))
                                    Text("概览").font(.system(size: 11.5, weight: .medium))
                                }
                                .foregroundStyle(.secondary).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            AccountPane(account: account)
                        }
                        .id(name)
                    } else {
                        OverviewPane(all: all) { signingIn = true }
                    }
                }
                .frame(maxWidth: 760, alignment: .leading)
                .padding(.horizontal, 30).padding(.top, 18).padding(.bottom, 36)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .siteManagement(signingIn: $signingIn, confirmCleanup: $confirmCleanup)
        .onChange(of: admin.accounts) { pick(all) }
        // The list beside it loads the checks and keeps the server's numbers fresh.
        .onAppear { pick(all) }
    }

    private func pick(_ all: [SiteAccount]) {
        guard let index = selection.pending, all.indices.contains(index) else { return }
        selection.account = all[index].name
        selection.pending = nil
    }
}

// MARK: 概览

private struct OverviewPane: View {
    let all: [SiteAccount]
    let connect: () -> Void
    private var admin = AdminStore.shared
    private var selection = SiteSelection.shared

    init(all: [SiteAccount], connect: @escaping () -> Void) { self.all = all; self.connect = connect }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("概览").font(.system(size: 20, weight: .semibold))
                    if admin.refreshedAt == nil {
                        Text(admin.signedIn ? "读取中…" : "还没有连接服务器").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
            }
            if admin.signedIn {
                figures.padding(.top, 24)
                server.padding(.top, 26)
                if let traffic = admin.traffic, !traffic.proxies.isEmpty { ProxyTrafficPanel(traffic: traffic).padding(.top, 24) }
                PoolPanel().padding(.top, 24)
            }
            if !all.isEmpty {
                accounts.padding(.top, 24)
                CheckLanes(accounts: all.filter(\.checkable)).padding(.top, 24)
            }
            if admin.signedIn {
                users.padding(.top, 24)
                if !admin.recent.isEmpty { requests.padding(.top, 24) }
            } else if all.isEmpty {
                SiteEmpty().padding(.top, 24)
            }
        }
    }

    private var figures: some View {
        let o = admin.overview
        let inUse = admin.accounts.compactMap(\.inUse).reduce(0, +), capacity = admin.accounts.compactMap(\.capacity).reduce(0, +)
        let cost = admin.accounts.compactMap(\.todayCost).reduce(0, +), count = admin.accounts.compactMap(\.todayRequests).reduce(0, +)
        let loaded = admin.refreshedAt != nil
        func seconds(_ ms: Int?) -> String? { ms.map { String(format: "%.1f", Double($0) / 1000) } }
        return HStack(alignment: .top, spacing: 0) {
            BigFigure(value: capacity > 0 ? "\(inUse)" : "—", unit: capacity > 0 ? "/\(capacity)" : "", label: "并发")
            BigFigure(value: loaded ? Fmt.usd(cost) : "—", unit: "", label: loaded ? "今日 · \(count.formatted()) 次" : "今日")
            BigFigure(value: seconds(o?.ttftP50) ?? "—", unit: o?.ttftP50 == nil ? "" : "s", label: "首字 · 中位")
            BigFigure(value: seconds(o?.durationP50) ?? "—", unit: o?.durationP50 == nil ? "" : "s", label: "耗时 · 中位")
            BigFigure(value: o?.qps.map { String(format: "%.1f", $0) } ?? "—", unit: "",
                      label: o?.qpsPeak.map { String(format: "QPS · 峰值 %.1f", $0) } ?? "QPS")
        }
    }

    private var server: some View {
        let o = admin.overview
        func ok(_ value: Bool?) -> (String, Color?) { value == nil ? ("—", nil) : value! ? ("正常", nil) : ("异常", Palette.alarm) }
        let memory = o?.memoryUsedMB.flatMap { used in o?.memoryTotalMB.map { String(format: "%.1f / %.1f GB", Double(used) / 1024, Double($0) / 1024) } }
        let cells: [(String, String, Color?)] = [
            ("CPU", o?.cpu.map { "\(Int($0.rounded()))%" } ?? "—", (o?.cpu ?? 0) >= 90 ? Palette.warn : nil),
            ("内存", [memory, o?.memoryPercent.map { "\(Int($0.rounded()))%" }].compactMap { $0 }.joined(separator: " · ").ifEmpty("—"),
             (o?.memoryPercent ?? 0) >= 90 ? Palette.warn : nil),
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
                Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 0) {
                    ForEach(0..<2, id: \.self) { row in
                        if row > 0 { Hairline().gridCellUnsizedAxes(.horizontal) }
                        GridRow {
                            ForEach(0..<4, id: \.self) { column in
                                let cell = cells[row * 4 + column]
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(cell.0).font(.system(size: 10.5)).foregroundStyle(.secondary)
                                    Text(cell.1).font(.system(size: 13, weight: .medium)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.8)
                                        .foregroundStyle(cell.2 ?? Color.primary)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 14).padding(.vertical, 11)
                            }
                        }
                    }
                }
            }
        }
    }

    /// Every account side by side: how much is used, when it resets, when the subscription ends.
    private var accounts: some View {
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "账号")
            SiteSheet {
                HStack(spacing: 14) {
                    Text("账号").frame(maxWidth: .infinity, alignment: .leading)
                    Text("5 小时").frame(width: 104, alignment: .leading)
                    Text("7 天").frame(width: 104, alignment: .leading)
                    Text("订阅").frame(width: 92, alignment: .leading)
                    Text("今日").frame(width: 58, alignment: .trailing)
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
                ForEach(all) { account in
                    Hairline()
                    AccountLine(account: account)
                        .contentShape(Rectangle())
                        .onTapGesture { selection.account = account.name }
                        .contextMenu { SiteAccountMenu(account: account) }
                }
            }
        }
    }

    private var users: some View {
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "用户", note: admin.ranking.isEmpty ? nil : "\(admin.ranking.count) 人 · \(Fmt.usd(admin.rankingCost)) · \(admin.rankingRequests.formatted()) 次") {
                HStack(spacing: 12) {
                    ForEach([1, 7, 30], id: \.self) { days in
                        let on = admin.rankDays == days
                        Button(days == 1 ? "今日" : "\(days) 天") { admin.rankDays = days }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? Color.primary : Color.secondary)
                    }
                }
            }
            if let note = admin.usersNote {
                Text(note).font(.system(size: 11)).foregroundStyle(Palette.warn).padding(.bottom, 6)
            }
            SiteSheet {
                if admin.ranking.isEmpty {
                    Text(admin.usersNote == nil ? "这段时间没人用过" : "读不到用户").font(.system(size: 11.5)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 11)
                } else {
                    let top = admin.ranking.first?.cost ?? 0
                    ForEach(Array(admin.ranking.enumerated()), id: \.element.id) { index, user in
                        if index > 0 { Hairline() }
                        HStack(alignment: .center, spacing: 12) {
                            Text("\(index + 1)").font(.system(size: 11)).foregroundStyle(.tertiary).frame(width: 16, alignment: .trailing)
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(user.display).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                if !user.username.isEmpty, !user.email.isEmpty {
                                    Text(user.email).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            Text("\(user.requests.formatted()) 次").font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                            Text(TokenFmt.count(Double(user.tokens))).font(.system(size: 11)).foregroundStyle(.secondary).frame(width: 56, alignment: .trailing)
                            Share(fraction: top > 0 ? user.cost / top : 0).frame(width: 70)
                            Text(Fmt.usd(user.cost)).font(.system(size: 12, weight: .semibold)).frame(width: 64, alignment: .trailing)
                        }
                        .monospacedDigit()
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .help(user.email)
                    }
                }
            }
        }
    }

    private var requests: some View {
        let names = Dictionary(admin.accounts.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
        return VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "最近请求", note: "\(admin.recent.count) 条")
            SiteSheet {
                HStack(spacing: 12) {
                    Text("时间").frame(width: 58, alignment: .leading)
                    Text("用户").frame(maxWidth: .infinity, alignment: .leading)
                    Text("账号").frame(width: 64, alignment: .leading)
                    Text("模型").frame(width: 96, alignment: .leading)
                    Text("tokens").frame(width: 104, alignment: .leading)
                    Text("耗时").frame(width: 44, alignment: .trailing)
                    Text("花费").frame(width: 62, alignment: .trailing)
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
                ForEach(admin.recent) { request in
                    Hairline()
                    HStack(spacing: 12) {
                        Text(request.at.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)))
                            .foregroundStyle(.secondary).frame(width: 58, alignment: .leading)
                        Text(request.user).fontWeight(.medium).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        Text(names[request.accountID] ?? "#\(request.accountID)").lineLimit(1).frame(width: 64, alignment: .leading)
                        Text(request.model).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).frame(width: 96, alignment: .leading)
                        TokenFlow(input: request.input, output: request.output, cached: request.cached).frame(width: 104, alignment: .leading)
                        Text(request.durationMs.map { String(format: "%.1fs", Double($0) / 1000) } ?? "—")
                            .foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                        Text(Sub2APIRecordsSheet.usd(request.cost)).fontWeight(.semibold).frame(width: 62, alignment: .trailing)
                    }
                    .font(.system(size: 11.5)).monospacedDigit()
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .help("输入 \(request.input.formatted()) · 输出 \(request.output.formatted()) · 缓存 \(request.cached.formatted())")
                }
            }
        }
    }
}

/// A request's tokens: in and out on one line, what was read from the cache (the context it carried) under it.
private struct TokenFlow: View {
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
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 8) {
                part("arrow.down", Self.short(input), Color(red: 0.16, green: 0.66, blue: 0.36))
                part("arrow.up", Self.short(output), Color(red: 0.55, green: 0.36, blue: 0.96))
            }
            if cached > 0 {
                part("archivebox", Self.short(cached), Color(red: 0.13, green: 0.47, blue: 0.85), tinted: true)
            }
        }
        .font(.system(size: 11)).monospacedDigit().lineLimit(1).fixedSize()
    }

    private func part(_ symbol: String, _ text: String, _ tint: Color, tinted: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(tint)
            Text(text).foregroundStyle(tinted ? tint : Color.primary)
        }
    }
}

/// One of the site's numbers, a size up from the small window's.
private struct BigFigure: View {
    let value: String
    let unit: String
    let label: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 1) {
                Text(value).font(.system(size: 22, weight: .semibold)).tracking(-0.4).foregroundStyle(Color.primary)
                if !unit.isEmpty { Text(unit).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary) }
            }
            .lineLimit(1).minimumScaleFactor(0.7)
            Text(label).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A share of the biggest, as a hairline: a user's of the top spender, a proxy's of the busiest, a fingerprint's odds.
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

/// An account in 概览's table.
private struct AccountLine: View {
    let account: SiteAccount
    private var checks = CheckStore.shared

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 7) {
                    VerdictDot(account: account, slot: .group)
                    Text(account.label).font(.system(size: 12.5, weight: .semibold)).lineLimit(1).opacity(account.idle ? 0.4 : 1)
                }
                HStack(spacing: 7) {
                    VerdictDot(account: account, slot: .verdict)
                    Text(account.mail.ifEmpty(account.line.text)).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                        .opacity(account.idle ? 0.4 : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            window(account.server?.fiveHour)
            window(account.server?.sevenDay)
            VStack(alignment: .leading, spacing: 2) {
                if let end = account.expires {
                    Text(SiteText.day(end)).font(.system(size: 12)).foregroundStyle(account.expiryTint ?? Color.primary)
                    Text(end < Date() ? "已过期" : "还有 \(max(0, Int(end.timeIntervalSinceNow / 86400))) 天")
                        .font(.system(size: 10.5)).foregroundStyle(account.expiryTint ?? Color.secondary)
                } else {
                    Text(account.plan ?? "—").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 92, alignment: .leading)
            VStack(alignment: .trailing, spacing: 2) {
                Text(account.server?.todayCost.map(Fmt.usd) ?? "—").font(.system(size: 12, weight: .medium))
                Text(account.server?.todayRequests.map { "\($0.formatted()) 次" } ?? "").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            .frame(width: 58, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    private func window(_ window: ServerWindow?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            QuotaLine(tag: "", window: window)
            Text(window.map { w in w.resetsAt.flatMap { $0 > Date() ? "\(ResetText.countdown(to: $0))后" : nil } ?? "未计时" } ?? " ")
                .font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 104, alignment: .leading)
    }
}

// MARK: One account

/// An account's page. What a check under way changes (`live`) is read only by the buttons and the two check
/// sections, each a view of its own, so a reply coming in a word at a time does not draw the whole page again.
private struct AccountPane: View {
    let account: SiteAccount
    private var history = UsageHistory.shared

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        let usage = account.server.map { history.records(for: $0.id) } ?? []
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(account.label).font(.system(size: 20, weight: .semibold)).lineLimit(1).textSelection(.enabled)
                    if account.gone {
                        Text(goneTag).font(.system(size: 11)).foregroundStyle(.secondary)
                            .padding(.horizontal, 9).padding(.vertical, 2.5)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                            .padding(.top, 3)
                    }
                }
                Spacer(minLength: 12)
                if account.checkable { AccountCheckButtons(account: account) }
            }
            if let server = account.server {
                facts(server).padding(.top, 22)
                HStack(spacing: 12) {
                    WindowCard(title: "5 小时", window: server.fiveHour)
                    WindowCard(title: "7 天", window: server.sevenDay)
                }
                .padding(.top, 14)
                UsageOverview(records: usage).padding(.top, 26)
            }
            if account.checkable || account.gone { CheckLanes(accounts: [account], opens: false, until: account.gone ? account.lastSeen : nil).padding(.top, 26) }
            if account.server != nil {
                UsageDetails(records: usage).padding(.top, 26)
            }
            CialloSection(account: account).padding(.top, 26)
            FingerprintSection(account: account).padding(.top, 26)
            if account.gone {
                HStack(spacing: 12) {
                    Text("不会再检测，也没有配额").font(.system(size: 11)).foregroundStyle(.tertiary)
                    Spacer(minLength: 8)
                    Button { RemovedAccounts.confirmForget([account]) } label: {
                        Text("彻底删除记录").font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.alarm)
                            .padding(.horizontal, 12).padding(.vertical, 4)
                            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.alarm.opacity(0.45), lineWidth: 0.5))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("删掉本机为它留着的 Key、检测记录、指纹记录和标记")
                }
                .padding(.top, 22)
            }
        }
    }

    /// 12/3 从服务器移除 · 检测记录留在本机
    private var goneTag: String {
        if let since = account.removed ?? nil { return "\(SiteText.day(since)) 从服务器移除 · 检测记录留在本机" }
        return "已从服务器移除 · 检测记录留在本机"
    }

    // MARK: Facts

    private func facts(_ server: ServerAccount) -> some View {
        // A row is its label and one text, or (the usage rows) three cells that line up from row to row.
        var rows: [(String, [String], Color?)] = []
        if let end = server.subscriptionExpires { rows.append(("订阅", [SiteText.subscription(end, plan: account.plan)], account.expiryTint)) }
        else if let plan = account.plan { rows.append(("订阅", [plan], nil)) }
        if let end = server.expiresAt, end != server.subscriptionExpires {
            rows.append(("账号到期", [SiteText.subscription(end, plan: nil)], server.subscriptionExpires == nil ? account.expiryTint : nil))
        }
        if let cycle = server.cycle { rows.append(("订阅周期", Self.usage(cycle.requests, cycle.tokens, cycle.cost), nil)) }
        rows.append(("今日", Self.usage(server.todayRequests, server.todayTokens, server.todayCost), nil))
        return SiteSheet {
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Hairline() }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.0).font(.system(size: 11.5)).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                    if row.1.count == 1 {
                        Text(row.1[0]).font(.system(size: 12)).monospacedDigit().foregroundStyle(row.2 ?? Color.primary)
                            .lineLimit(2).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            ForEach(Array(row.1.enumerated()), id: \.offset) { column, cell in
                                Text(cell).frame(width: column < row.1.count - 1 ? 84 : nil, alignment: .leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .font(.system(size: 12)).monospacedDigit().lineLimit(1).textSelection(.enabled)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
            }
        }
    }

    /// [1.1K req, 138.8M, $35.54]: always three cells, so the columns line up; — for what is unknown.
    private static func usage(_ requests: Int?, _ tokens: Int?, _ cost: Double?) -> [String] {
        [requests.map { compact(Double($0)) + " req" } ?? "—", tokens.map { compact(Double($0)) } ?? "—",
         cost.map { "$" + $0.formatted(.number.precision(.fractionLength(2))) } ?? "—"]
    }

    /// 276, 28.3K, 138.8M
    private static func compact(_ value: Double) -> String {
        for (limit, unit) in [(1e9, "B"), (1e6, "M"), (1e3, "K")] where value >= limit {
            return (value / limit).formatted(.number.precision(.fractionLength(1))) + unit
        }
        return Int(value).formatted()
    }

    /// The last row of a list cut short: show the rest, or fold it again.
    static func more(_ title: String, _ action: @escaping () -> Void) -> some View {
        HStack {
            SiteLink(title: title, action: action)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
    }

    static func quiet(_ text: String) -> some View {
        SiteSheet {
            Text(text).font(.system(size: 12)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 12)
        }
    }
}

/// Ciallo and 指纹 at the top of an account's page, or 停止 for the one running.
private struct AccountCheckButtons: View {
    let account: SiteAccount
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let preparing = account.server.map { checks.preparing.contains($0.id) } ?? false
        let busy = live.running || live.fingerprinting || preparing || runner.waiting.contains(account.name)
        LeadButton(title: live.running ? "停止" : "Ciallo", quiet: live.running) {
            live.running ? runner.stop() : runner.begin(account, .ciallo)
        }
        .disabled(busy && !live.running).opacity(busy && !live.running ? 0.35 : 1)
        LeadButton(title: live.fingerprinting ? "停止" : "指纹", quiet: true) {
            live.fingerprinting ? runner.stop() : runner.begin(account, .fingerprint)
        }
        .disabled((busy && !live.fingerprinting) || !checks.hasFingerprintEnv)
        .opacity((busy && !live.fingerprinting) || !checks.hasFingerprintEnv ? 0.35 : 1)
        .help(checks.hasFingerprintEnv ? "三轮采样，看回答的是不是这个模型" : "还没有安装指纹环境：在左下角的菜单里安装")
    }
}

// MARK: Ciallo

private struct CialloSection: View {
    let account: SiteAccount
    private var checks = CheckStore.shared
    @State private var allCiallo = false

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let records = Array(checks.records(for: account.name).reversed())
        let judged = records.filter { !$0.quota }
        let good = judged.filter { $0.verdict == .normal }.count, bad = judged.filter { $0.verdict == .abnormal }.count
        let failed = judged.filter { $0.verdict == .failed }.count, open = judged.filter { $0.verdict == .unmarked }.count
        let note = judged.isEmpty ? nil : good == judged.count ? "\(good) 次全部正常"
            : (["\(judged.count) 次", good > 0 ? "正常 \(good)" : nil, bad > 0 ? "异常 \(bad)" : nil, failed > 0 ? "失败 \(failed)" : nil,
                open > 0 ? "待标记 \(open)" : nil] as [String?]).compactMap { $0 }.joined(separator: " · ")
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "Ciallo", note: note) { Text("\(checks.model) · \(checks.effort)").monospacedDigit() }
            if account.gone && records.isEmpty {
                AccountPane.quiet("没有 Ciallo 记录")
            } else if !account.checkable && records.isEmpty {
                AccountPane.quiet("Ciallo 检测只支持 OpenAI 账号")
            } else if records.isEmpty && !live.running {
                AccountPane.quiet("还没有检测过")
            } else {
                SiteSheet {
                    CheckReply(account: account).padding(14)
                    ForEach(records.prefix(allCiallo ? 100 : 5)) { record in
                        Hairline()
                        HistoryLine(record: record)
                    }
                    if records.count > 5 {
                        Hairline()
                        AccountPane.more(allCiallo ? "收起" : "显示全部 \(min(records.count, 100)) 条") { allCiallo.toggle() }
                    }
                }
            }
        }
    }
}

// MARK: 指纹

private struct FingerprintSection: View {
    let account: SiteAccount
    private var checks = CheckStore.shared
    @State private var allFingerprints = false
    /// The fingerprint whose candidates are open.
    @State private var openFingerprint: String?

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let records = Array(checks.fingerprints(for: account.name).reversed())
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "指纹", note: records.isEmpty ? nil : "\(records.count) 次") {
                if !checks.hasFingerprintEnv {
                    SiteLink(title: checks.installing ? "正在安装…" : "安装指纹环境", enabled: !checks.installing) {
                        Task { await checks.installFingerprintEnv() }
                    }
                } else {
                    Text(checks.fingerprintModel).monospacedDigit()
                }
            }
            if live.fingerprinting {
                SiteSheet {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(checks.fingerprintStatus ?? "三轮采样中…").font(.system(size: 12)).foregroundStyle(.secondary)
                        FingerprintProgress(live: live)
                    }
                    .padding(14)
                }
            } else if let error = live.fingerprintError {
                SiteSheet { Text("失败：\(error)").font(.system(size: 12)).foregroundStyle(Palette.warn).frame(maxWidth: .infinity, alignment: .leading).padding(14) }
            } else if !records.isEmpty {
                SiteSheet {
                    ForEach(Array(records.prefix(allFingerprints ? 30 : 5).enumerated()), id: \.element.id) { index, record in
                        if index > 0 { Hairline() }
                        let open = openFingerprint == record.id
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { openFingerprint = open ? nil : record.id }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.tertiary)
                                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                                Text(record.date.map { $0.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) } ?? record.time)
                                    .foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
                                if let error = record.error {
                                    Text("失败：\(error)").foregroundStyle(Palette.warn).lineLimit(1)
                                } else {
                                    Text([record.prediction, record.probability.map(SiteText.percent)].compactMap { $0 }.joined(separator: " "))
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                if let match = record.match {
                                    Text(match ? "一致" : "不一致").fontWeight(.semibold).foregroundStyle(match ? Color.primary : Palette.alarm)
                                }
                            }
                            .font(.system(size: 11.5)).monospacedDigit()
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if open {
                            FingerprintResult(record: record).padding(.horizontal, 14).padding(.bottom, 14).padding(.top, 4)
                        }
                    }
                    if records.count > 5 {
                        Hairline()
                        AccountPane.more(allFingerprints ? "收起" : "显示全部 \(min(records.count, 30)) 条") { allFingerprints.toggle() }
                    }
                }
            } else {
                AccountPane.quiet(account.gone ? "没有指纹记录" : !account.checkable ? "指纹检测只支持 OpenAI 账号" : checks.hasFingerprintEnv ? "还没有检测过" : "还没有安装指纹检测环境")
            }
        }
    }
}

/// One of an account's two windows, large: how much is left as a number and 20 cells, when it resets, what it has cost so far.
private struct WindowCard: View {
    let title: String
    let window: ServerWindow?

    var body: some View {
        let used = window.map { max(0, min(100, $0.utilization)) }
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(used.map { "\(Int((100 - $0).rounded()))" } ?? "—").font(.system(size: 26, weight: .semibold)).tracking(-0.5)
                    .foregroundStyle(used == nil ? Color.secondary : QuotaLine.tint(used))
                if used != nil { Text("% 剩余").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary) }
            }
            .padding(.top, 6)
            HStack(spacing: 3) {
                let lit = used.map { Int(((100 - $0) / 5).rounded()) } ?? 0
                ForEach(0..<20, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(index < lit ? QuotaLine.tint(used).opacity(0.85) : Color.primary.opacity(0.1))
                        .frame(maxWidth: .infinity).frame(height: 10)
                }
            }
            .padding(.top, 10)
            if let window {
                Text(SiteText.reset(window) + (window.resetsAt.flatMap { $0 > Date() ? "（\(ResetText.moment($0))）" : nil } ?? ""))
                    .font(.system(size: 11.5)).padding(.top, 12)
                Text(["已用 \(Fmt.usd(window.cost))", window.requests > 0 ? "\(window.requests.formatted()) 次" : nil,
                      window.tokens > 0 ? TokenFmt.count(Double(window.tokens)) + " tokens" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.top, 3)
            } else {
                Text("服务器没有给出这个窗口").font(.system(size: 11.5)).foregroundStyle(.secondary).padding(.top, 12)
            }
        }
        .monospacedDigit().lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.back))
    }
}

/// One past Ciallo check; its mark can be changed from the menu.
private struct HistoryLine: View {
    let record: CheckRecord

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(record.date.map { $0.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) } ?? record.time)
                .foregroundStyle(.secondary).frame(width: 92, alignment: .leading)
            Text((record.ok ? record.reply : record.error)?.replacingOccurrences(of: "\n", with: " ") ?? "")
                .foregroundStyle(record.ok ? Color.primary : Palette.warn).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help((record.ok ? record.reply : record.error) ?? "")
            Text(record.first_token.map { String(format: "%.1fs", $0) } ?? "").foregroundStyle(.secondary).frame(width: 40, alignment: .trailing)
            verdict.fontWeight(.semibold).frame(width: 56, alignment: .trailing)
        }
        .font(.system(size: 11.5)).monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 8)
        .contentShape(Rectangle())
        .contextMenu {
            if record.ok {
                Button("标为正常") { CheckStore.shared.mark(record, "正常") }
                Button("标为异常") { CheckStore.shared.mark(record, "异常") }
                Button("清除标记") { CheckStore.shared.mark(record, nil) }.disabled(record.mark == nil)
            }
        }
    }

    @ViewBuilder private var verdict: some View {
        switch record.verdict {
        case .normal: Text("正常")
        case .abnormal: Text("异常").foregroundStyle(Palette.alarm)
        case .unmarked: Text("待标记").foregroundStyle(.secondary)
        case .quota: Text("额度用尽").foregroundStyle(Palette.warn)
        case .failed: Text("失败\(record.status.map { " \($0)" } ?? "")").foregroundStyle(Palette.warn)
        }
    }
}

/// The latest fingerprint: the model it most looks like, how sure, and the runners-up.
private struct FingerprintResult: View {
    let record: FingerprintRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = record.error {
                Text("失败：\(error)").font(.system(size: 12)).foregroundStyle(Palette.warn)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(record.prediction ?? "—").font(.system(size: 15, weight: .semibold))
                    if let p = record.probability { Text(SiteText.percent(p)).font(.system(size: 12)).foregroundStyle(.secondary) }
                    if let match = record.match {
                        Text(match ? "和请求的模型一致" : "和请求的 \(record.model ?? "模型") 不一致")
                            .font(.system(size: 11.5, weight: .medium)).foregroundStyle(match ? Color.secondary : Palette.alarm)
                    }
                    Spacer(minLength: 4)
                    Text(record.date.map(SiteText.ago) ?? "").font(.system(size: 11)).foregroundStyle(.secondary)
                }
                ForEach(Array((record.candidates ?? []).prefix(5).enumerated()), id: \.offset) { _, candidate in
                    HStack(spacing: 10) {
                        Text(candidate.name).font(.system(size: 11.5)).lineLimit(1).frame(width: 170, alignment: .leading)
                        Share(fraction: (candidate.probability ?? 0) <= 1 ? candidate.probability ?? 0 : (candidate.probability ?? 0) / 100)
                        Text(SiteText.percent(candidate.probability ?? 0)).font(.system(size: 11)).foregroundStyle(.secondary)
                            .frame(width: 40, alignment: .trailing)
                    }
                }
                if let warning = record.warning, !warning.isEmpty {
                    Text(warning).font(.system(size: 11)).foregroundStyle(Palette.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
