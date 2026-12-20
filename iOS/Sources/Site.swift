import SwiftUI
import UIKit

/// 站点, the home page: every upstream account as one row of the same sheet — what it is, how much of its 5-hour
/// and 7-day windows is left — with a Ciallo and a fingerprint button, as in the Mac app's small window. A tap on a
/// row opens that account's page; a row opens in place only when a check it ran finishes, for the reply and its
/// mark. Server and users are behind 详情. No account is drawn differently from the others: colour appears only
/// where something is wrong.
struct SitePage: View {
    @State private var opened: Set<String> = []
    /// Rows a finished check opened by itself: they close again once the reply is marked.
    @State private var auto: Set<String> = []
    /// `-site.open 0` at launch keeps that row open, for screenshots.
    private let pinned = Int(UserDefaults.standard.string(forKey: "site.open") ?? "")
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared

    var body: some View {
        let all = SiteAccount.all, removed = SiteAccount.removed
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(all)
                if all.isEmpty && removed.isEmpty { SiteEmpty().padding(.top, 28) } else { list(all, removed).padding(.top, 12) }
            }
            .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, 44)
        }
        .scrollIndicators(.never)
        .background(Palette.window)
        .refreshable { await reload() }
        // A tap anywhere a button or a row does not take folds every open row away.
        .contentShape(Rectangle())
        .onTapGesture(perform: collapse)
        .navigationTitle("站点")
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: checks.live) { old, new in
            guard !runner.quiet else { return }
            for (name, now) in new where !opened.contains(name) {
                let before = old[name] ?? CheckLive()
                guard (before.running && !now.running) || (before.fingerprinting && !now.fingerprinting) else { continue }
                auto.insert(name)
                withAnimation(.snappy(duration: 0.24)) { _ = opened.insert(name) }
            }
        }
    }

    private func reload() async {
        await RefreshClock.shared.beat(checks: true)
    }

    private func header(_ all: [SiteAccount]) -> some View {
        let state = SiteStatus.current
        return HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 7) {
                    Text(API.site.host ?? "站点").font(.site(13, .semibold)).lineLimit(1)
                    RefreshRing()
                }
                if !state.text.isEmpty {
                    Text(state.text).font(.site(11)).monospacedDigit().lineLimit(1)
                        .foregroundStyle(state.tint ?? Color.secondary)
                }
            }
            Spacer(minLength: 8)
            if admin.signedIn || !all.isEmpty {
                LeadButton(title: "详情", quiet: true) { SiteNav.shared.overview() }
            }
            SiteLead(all: all)
            if admin.signedIn || !all.isEmpty { SiteManageMenu(all: all) }
        }
        .padding(.horizontal, 2).padding(.top, 4)
        .frame(minHeight: 36)
    }

    /// Split by the ChatGPT group once it is known: 接单中 first, then 暂停接单 (taken out of it), then 已移除.
    /// Before that — no such group — one list without headings.
    private func list(_ all: [SiteAccount], _ removed: [SiteAccount]) -> some View {
        let grouped = admin.signedIn && admin.chatGPTGroupID != nil
        let serving = grouped ? all.filter { $0.inService != false } : all
        let paused = grouped ? all.filter { $0.inService == false } : []
        return VStack(alignment: .leading, spacing: 18) {
            if grouped {
                FoldSection(title: "接单中", count: serving.count, key: "site.serving.open", initially: true) {
                    rows(serving, pins: true)
                }
                if !paused.isEmpty {
                    FoldSection(title: "暂停接单", count: paused.count, key: "site.paused.open", initially: true) {
                        rows(paused, pins: false)
                    }
                }
            } else if !serving.isEmpty {
                SiteSheet { rows(serving, pins: true) }
            }
            if !removed.isEmpty { RemovedGroup(accounts: removed) }
        }
    }

    @ViewBuilder private func rows(_ accounts: [SiteAccount], pins: Bool) -> some View {
        ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
            if index > 0 { Hairline() }
            row(account, pin: pins && pinned == index)
        }
    }

    private func row(_ account: SiteAccount, pin: Bool) -> some View {
        AccountRow(account: account, open: opened.contains(account.name) || pin, collapse: collapse, marked: { settle(account.name) })
            .background(Palette.back)
            .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contextMenu { SiteAccountMenu(account: account, details: true) }
    }

    private func collapse() {
        guard !opened.isEmpty else { return }
        auto.removeAll()
        withAnimation(.snappy(duration: 0.24)) { opened.removeAll() }
    }

    /// Marked: a row that opened by itself has done its job.
    private func settle(_ name: String) {
        guard auto.remove(name) != nil else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(450))
            withAnimation(.snappy(duration: 0.24)) { _ = opened.remove(name) }
        }
    }
}

// MARK: Running checks

/// The checks started from any page: one account's, or 全部检测's batch. They run on the server, which opens a
/// key first for an account without one.
@Observable @MainActor
final class SiteRunner {
    static let shared = SiteRunner()
    /// The accounts of the 全部检测 in progress.
    private(set) var batch: Set<String> = []
    /// Stopped by hand: the rows that end because of it do not open.
    private(set) var quiet = false
    private var checks: CheckStore { .shared }

    /// Those of a check under way still waiting for their key.
    var waiting: Set<String> { checks.waiting }

    func running(_ name: String) -> Bool {
        checks.live[name].map { $0.running || $0.fingerprinting } ?? false
    }

    var active: Set<String> { batch.filter { waiting.contains($0) || running($0) } }

    func begin(_ account: SiteAccount, _ kind: CheckKind) {
        quiet = false
        Task { await checks.start(kind, [account]) }
    }

    /// Every account that can be checked, in one go.
    func checkAll(_ all: [SiteAccount], _ kind: CheckKind) {
        let targets = all.filter(\.checkable)
        guard !targets.isEmpty else { return }
        quiet = false
        batch = Set(targets.map(\.name))
        Task { await checks.start(kind, targets) }
    }

    func stop() {
        quiet = true
        batch = []
        checks.stop()
    }
}

/// The site's state in a few words — nothing while it runs normally.
@MainActor
enum SiteStatus {
    static var current: (text: String, tint: Color?) {
        let admin = AdminStore.shared
        guard admin.signedIn else { return ("未连接", nil) }
        guard let o = admin.overview else { return (admin.overviewNote == nil ? (admin.refreshing ? "读取中…" : "已连接") : "读不到服务器负载", nil) }
        let broken = o.dbOK == false || o.redisOK == false
        return (broken ? "依赖异常" : "", broken ? Palette.alarm : nil)
    }
}

/// The page's one dark thing: check every account, or stop the checks that are running.
struct SiteLead: View {
    let all: [SiteAccount]
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared

    init(all: [SiteAccount]) { self.all = all }

    var body: some View {
        let active = runner.active
        if !admin.signedIn && all.isEmpty {
            LeadButton(title: "连接服务器", quiet: false) { SiteAsk.shared.signingIn = true }
        } else if !active.isEmpty {
            LeadButton(title: "停止 · \(runner.batch.count - active.count) / \(runner.batch.count)", quiet: true, action: runner.stop)
        } else if checks.busy {
            LeadButton(title: "停止", quiet: true, action: runner.stop)
        } else {
            // Only those in the ChatGPT group: 暂停接单 serves nobody, so its answer can wait for a check of its own.
            // While the group is not known (nil) every account counts as serving, as the list itself does.
            let serving = all.filter { $0.inService != false }
            let none = !serving.contains(where: \.checkable)
            LeadButton(title: "全部检测", quiet: false) { runner.checkAll(serving, .ciallo) }
                .disabled(none).opacity(none ? 0.35 : 1)
        }
    }
}

/// Everything that is not a single account's, behind the dots.
struct SiteManageMenu: View {
    let all: [SiteAccount]
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared

    init(all: [SiteAccount]) { self.all = all }

    var body: some View {
        // Like 全部检测, only the accounts taking orders.
        let serving = all.filter { $0.inService != false }
        Menu {
            Section("Ciallo 检测用 \(checks.model) · \(checks.effort)") {
                Button("全部指纹检测") { SiteRunner.shared.checkAll(serving, .fingerprint) }
                    .disabled(!checks.hasFingerprintEnv || checks.busy || !serving.contains(where: \.checkable))
                if !checks.hasFingerprintEnv {
                    Button(checks.installing ? "正在安装指纹环境…" : "安装指纹环境") { Task { await checks.installFingerprintEnv() } }
                        .disabled(checks.installing)
                }
            }
            Section {
                Button("导出记录") { SiteAsk.shared.export() }.disabled(checks.history.isEmpty)
                if admin.signedIn {
                    Button("清理检测 Key…") { SiteAsk.shared.cleanup = true }.disabled(checks.busy)
                }
            }
            Section {
                if admin.signedIn {
                    Button("退出管理员\(admin.email.map { "（\(API.shortName($0))）" } ?? "")", role: .destructive) { admin.signOut() }
                } else {
                    Button("连接服务器…") { SiteAsk.shared.signingIn = true }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 13 * zoom, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 30, height: 36).contentShape(Rectangle())
        }
    }
}

/// A row's long-press menu, the same on every page: its details, its name, in or out of the ChatGPT group, deleting.
struct SiteAccountMenu: View {
    let account: SiteAccount
    /// Offers the account's own page (not on that page itself).
    var details = false

    var body: some View {
        if details {
            Button { SiteNav.shared.open(account.name) } label: { Label("看详情", systemImage: "info.circle") }
        }
        Button { UIPasteboard.general.string = account.name } label: { Label("拷贝名称", systemImage: "doc.on.doc") }
        if let server = account.server, AdminStore.shared.signedIn {
            Divider()
            if let serving = account.inService {
                Button {
                    Task { if let error = await AdminStore.shared.setInChatGPT(server, !serving) { AdminStore.shared.message = error } }
                } label: {
                    Label(serving ? "移出 ChatGPT 分组" : "放回 ChatGPT 分组", systemImage: serving ? "minus.circle" : "plus.circle")
                }
            }
            Button(role: .destructive) { SiteAsk.shared.delete = account } label: { Label("从服务器删除…", systemImage: "trash") }
        }
    }
}

struct SiteEmpty: View {
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared

    var body: some View {
        Text(!admin.signedIn ? "还没有连接服务器。\n用站点管理员账号连接后，这里是每个上游账号的额度和到期时间；点一下就能做 Ciallo 和指纹检测。服务器负载和用户用量在「详情」里。"
             : admin.refreshing || !checks.loaded ? "读取中…"
             : "服务器上还没有账号。")
            .font(.site(12)).lineSpacing(4).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 2)
    }
}

// MARK: 已移除

/// 已移除: accounts the server no longer lists but that left a key or records on it. Only judged once the server's
/// accounts were read in full and the records are loaded, so a slow or failed read never moves anything. When each
/// was first seen gone is kept on this phone; those gone before it first looked have no date.
@Observable @MainActor
final class RemovedAccounts {
    static let shared = RemovedAccounts()
    private static let datesKey = "site.removed", seededKey = "site.removed.seeded"

    /// Name → when seen gone; 0 for "before this phone looked".
    private var dates: [String: Double]

    private init() { dates = UserDefaults.standard.dictionary(forKey: Self.datesKey) as? [String: Double] ?? [:] }

    /// Whether what is on the server and what the check service keeps are both known, so 已移除 can be told.
    static var known: Bool {
        let admin = AdminStore.shared
        return admin.signedIn && admin.accountsRead && CheckStore.shared.loaded
    }

    /// Names with a key, check or fingerprint kept that the server does not list.
    static var names: Set<String> {
        guard known else { return [] }
        return CheckStore.shared.knownNames.subtracting(AdminStore.shared.accounts.map(\.name))
    }

    func since(_ name: String) -> Date? { dates[name].flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }

    /// Dates the newly gone, forgets those back on the server or with nothing left.
    func update() {
        guard Self.known else { return }
        let gone = Self.names
        let defaults = UserDefaults.standard
        let seeded = defaults.bool(forKey: Self.seededKey)
        var next = dates.filter { gone.contains($0.key) }
        for name in gone where next[name] == nil { next[name] = seeded ? Date().timeIntervalSince1970 : 0 }
        if next != dates { dates = next; defaults.set(next, forKey: Self.datesKey) }
        if !seeded { defaults.set(true, forKey: Self.seededKey) }
    }

    #if targetEnvironment(simulator)
    func demo(_ dates: [String: Date?]) { self.dates = dates.mapValues { $0?.timeIntervalSince1970 ?? 0 } }
    #endif
}

extension SiteAccount {
    /// 已于 12/3 移除; for one gone before this phone looked, when it was last checked.
    @MainActor var removedText: String {
        if let since = removed ?? nil { return "已于 \(SiteText.day(since)) 移除" }
        return lastSeen.map { "已移除 · 最后检测 \(SiteText.day($0))" } ?? "已移除"
    }
}

/// One part of the list: a heading on the window's grey — an arrow, the name, how many — and its rows on a sheet
/// of their own under it, which the heading folds away. Whether it is open is kept under `key`.
struct FoldSection<Rows: View>: View {
    let title: String
    let count: Int
    var note: String? = nil
    @AppStorage private var open: Bool
    @ViewBuilder let rows: Rows

    init(title: String, count: Int, note: String? = nil, key: String, initially: Bool, @ViewBuilder rows: () -> Rows) {
        self.title = title; self.count = count; self.note = note
        _open = AppStorage(wrappedValue: initially, key)
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 8 * zoom, weight: .bold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                    Text(title).fontWeight(.semibold).foregroundStyle(.secondary)
                    Text("· \(count)").foregroundStyle(.tertiary)
                    Spacer(minLength: 8)
                    if open, let note { Text(note).foregroundStyle(.tertiary) }
                }
                .font(.site(11)).monospacedDigit()
                .padding(.horizontal, 2).padding(.vertical, 6).padding(.bottom, open ? 1 : 0)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -6)
            .padding(.bottom, open ? 7 : 0)
            if open {
                SiteSheet { rows }.transition(.opacity)
            }
        }
    }
}

/// The foot of the list: 已移除 · N, folded at first, the gone accounts under it a step fainter.
struct RemovedGroup: View {
    let accounts: [SiteAccount]

    var body: some View {
        FoldSection(title: "已移除", count: accounts.count, note: "只看记录", key: "site.removed.open", initially: false) {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                if index > 0 { Hairline() }
                RemovedRow(account: account)
                    .background(Palette.back)
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .contextMenu { RemovedMenu(account: account) }
            }
        }
    }
}

/// One gone account: a dashed ring where the group light was, its last Ciallo below, when it went, no quota or checks.
/// A tap opens its records.
private struct RemovedRow: View {
    let account: SiteAccount
    private var checks = CheckStore.shared

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle().strokeBorder(Color.primary.opacity(0.5), style: StrokeStyle(lineWidth: 1.1, dash: [1.6, 1.3]))
                        .frame(width: 6, height: 6)
                    Text(account.label).font(.site(13.5, .medium)).lineLimit(1).truncationMode(.middle)
                    if !account.mail.isEmpty {
                        Text(account.mail).font(.site(11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                HStack(spacing: 7) {
                    verdict.frame(width: 6, height: 6)
                    Text(account.removedText).font(.site(11)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .opacity(0.45)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12).padding(.leading, 14).padding(.trailing, 12)
        .contentShape(Rectangle())
        .onTapGesture { SiteNav.shared.open(account.name) }
    }

    @ViewBuilder private var verdict: some View {
        switch checks.latest[account.name]?.verdict {
        case .normal?: Circle().fill(VerdictDot.green)
        case .abnormal?: Circle().fill(VerdictDot.yellow)
        default: Color.clear
        }
    }
}

struct RemovedMenu: View {
    let account: SiteAccount
    var details = true

    var body: some View {
        if details {
            Button { SiteNav.shared.open(account.name) } label: { Label("看记录", systemImage: "info.circle") }
        }
        Button { UIPasteboard.general.string = account.name } label: { Label("拷贝名称", systemImage: "doc.on.doc") }
        Divider()
        Button(role: .destructive) { SiteAsk.shared.forget = [account] } label: { Label("彻底删除记录…", systemImage: "trash") }
        let all = SiteAccount.removed
        if all.count > 1 {
            Button(role: .destructive) { SiteAsk.shared.forget = all } label: { Label("删除全部 \(all.count) 个已移除账号的记录…", systemImage: "trash") }
        }
    }
}

// MARK: Pieces

/// A capsule on the summary line: dark for the thing to do, quiet while it is being done.
struct LeadButton: View {
    let title: String
    let quiet: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title).font(.site(11.5, .semibold)).monospacedDigit()
                .foregroundStyle(quiet ? Color.primary : Palette.inkText)
                .padding(.horizontal, 13 * zoom).padding(.vertical, 5 * zoom)
                .background(Capsule().fill(quiet ? Color.primary.opacity(0.06) : Palette.ink))
                .padding(.vertical, 6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -6)
        .fixedSize()
    }
}

/// The line above a sheet: what it lists on the left, something small on the right.
struct SiteLabel<Trailing: View>: View {
    let title: String
    var note: String? = nil
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title).fontWeight(.semibold).foregroundStyle(Color.primary)
            if let note { Text(note).monospacedDigit() }
            Spacer(minLength: 8)
            trailing
        }
        .font(.site(11)).foregroundStyle(.secondary).lineLimit(1)
        .padding(.horizontal, 2).padding(.bottom, 7)
    }
}

extension SiteLabel where Trailing == EmptyView {
    init(title: String, note: String? = nil) { self.init(title: title, note: note) { EmptyView() } }
}

/// The one surface: a sheet whose rows are told apart by hairlines.
struct SiteSheet<Rows: View>: View {
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(spacing: 0) { rows }
            .frame(maxWidth: .infinity)
            .background(Palette.back)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct Hairline: View {
    var body: some View { Rectangle().fill(Color.primary.opacity(0.07)).frame(height: 1) }
}

/// A plain blue word that does something.
struct SiteLink: View {
    let title: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.plain)
            .font(.site(11.5, .semibold))
            .foregroundStyle(enabled ? Palette.link : Color.secondary)
            .disabled(!enabled)
            .fixedSize()
    }
}

/// Words picked from a few beside each other, the chosen one dark: 今日 7 天 30 天 and the like.
struct SiteChoice<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 12) {
            ForEach(options, id: \.0) { value, title in
                Button { selection = value } label: {
                    Text(title).fontWeight(value == selection ? .semibold : .regular)
                        .foregroundStyle(value == selection ? Color.primary : Color.secondary)
                        .padding(.vertical, 8).padding(.horizontal, 3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -8).padding(.horizontal, -3)
            }
        }
        .font(.site(11))
    }
}

enum SiteText {
    /// 12/12 this year, 2027/1/8 otherwise.
    static func day(_ date: Date) -> String {
        let parts = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let short = "\(parts.month ?? 0)/\(parts.day ?? 0)"
        return parts.year == Calendar.current.component(.year, from: Date()) ? short : "\(parts.year ?? 0)/\(short)"
    }

    static func ago(_ date: Date) -> String {
        let seconds = Int(-date.timeIntervalSinceNow)
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前" }
        if Calendar.current.isDateInToday(date) { return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        return day(date)
    }

    static func percent(_ p: Double) -> String { String(format: "%.0f%%", p <= 1 ? p * 100 : p) }

    /// 2min, 3h, 5d: how long ago, as short as it goes.
    static func brief(_ date: Date) -> String {
        let seconds = max(0, Int(-date.timeIntervalSinceNow))
        if seconds < 60 { return "刚刚" }
        if seconds < 3600 { return "\(seconds / 60)min" }
        if seconds < 86400 { return "\(seconds / 3600)h" }
        return "\(seconds / 86400)d"
    }

    /// "gpt-6.2-sol 100%（2min）"; whether it matches is in the colour.
    static func fingerprint(_ record: FingerprintRecord) -> String? {
        guard let prediction = record.prediction else { return nil }
        return prediction + (record.probability.map { " " + percent($0) } ?? "") + (record.date.map { "（\(brief($0))）" } ?? "")
    }

    /// "Plus · 2026/12/12 · 还有 9 天"
    static func subscription(_ end: Date, plan: String?) -> String {
        let left = end.timeIntervalSinceNow
        let rest = left < 0 ? "已过期" : left < 86400 ? "不到 1 天" : "还有 \(Int(left / 86400)) 天"
        return [plan, end.formatted(.dateTime.year().month(.defaultDigits).day()), rest].compactMap { $0 }.joined(separator: " · ")
    }

    /// "4 小时 58 分后重置", or that the window has not started.
    static func reset(_ window: ServerWindow) -> String {
        window.resetsAt.flatMap { $0 > Date() ? "\(ResetText.countdown(to: $0))后重置" : nil } ?? "还没有开始计时"
    }
}

/// When a rate-limit window comes back, in the words the Mac app uses.
enum ResetText {
    /// 20:10 today, 明天 02:00 tomorrow, 11月20日 otherwise.
    static func moment(_ date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return date.formatted(.dateTime.hour().minute()) }
        if calendar.isDateInTomorrow(date) { return "明天 " + date.formatted(.dateTime.hour().minute()) }
        return date.formatted(.dateTime.month().day())
    }
    static func countdown(to date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(now)))
        let hours = seconds / 3600, minutes = seconds % 3600 / 60
        if hours >= 24 { return "\(hours / 24) 天 \(hours % 24) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(max(minutes, 1)) 分钟"
    }
}

extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

// MARK: One account

/// One row: an account on the server, a key kept for checks, or both.
struct SiteAccount: Identifiable {
    let name: String
    let server: ServerAccount?
    let key: CheckKey?
    /// Gone from the server, kept only for its records: when that was seen (nil when it went before this phone looked).
    var removed: Date?? = nil
    /// The name its records last gave it, for an account that has neither a server row nor a key.
    var recorded: String? = nil
    var id: String { name }
    var gone: Bool { removed != nil }

    /// The server's accounts, then the keys kept for accounts the server does not list. Once the server's accounts
    /// are read, a key whose account is not among them belongs to 已移除 instead.
    @MainActor static var all: [SiteAccount] {
        let admin = AdminStore.shared, checks = CheckStore.shared
        let keys = checks.keyByName
        let onServer = admin.accounts.map { SiteAccount(name: $0.name, server: $0, key: keys[$0.name]) }
        if RemovedAccounts.known { return onServer }
        let names = Set(admin.accounts.map(\.name))
        return onServer + checks.keys.filter { !names.contains($0.name) }.map { SiteAccount(name: $0.name, server: nil, key: $0) }
    }

    /// 已移除: accounts with a key or records that the server, read in full, no longer lists. Newest gone first.
    @MainActor static var removed: [SiteAccount] {
        guard RemovedAccounts.known else { return [] }
        let checks = CheckStore.shared, store = RemovedAccounts.shared
        let keys = checks.keyByName
        return RemovedAccounts.names.map { name in
            SiteAccount(name: name, server: nil, key: keys[name], removed: .some(store.since(name)), recorded: checks.recordedLabels[name])
        }
        .sorted { ($0.removed??.timeIntervalSince1970 ?? 0, $0.lastSeen?.timeIntervalSince1970 ?? 0, $1.name) > ($1.removed??.timeIntervalSince1970 ?? 0, $1.lastSeen?.timeIntervalSince1970 ?? 0, $0.name) }
    }

    /// The account by name, wherever it is listed: the same as looking it up in `all`, then `removed`, without
    /// building either.
    @MainActor static func named(_ name: String) -> SiteAccount? {
        let checks = CheckStore.shared, key = checks.keyByName[name]
        if let server = AdminStore.shared.accounts.first(where: { $0.name == name }) { return SiteAccount(name: name, server: server, key: key) }
        guard RemovedAccounts.known else { return key.map { SiteAccount(name: name, server: nil, key: $0) } }
        guard checks.knownNames.contains(name) else { return nil }
        return SiteAccount(name: name, server: nil, key: key, removed: .some(RemovedAccounts.shared.since(name)), recorded: checks.recordedLabels[name])
    }

    /// The newest check or fingerprint kept for it.
    @MainActor var lastSeen: Date? { CheckStore.shared.lastSeen[name] }

    var checkable: Bool { !gone && (key != nil || server?.platform == "openai") }
    var label: String { server?.label ?? key?.label ?? recorded ?? name }
    /// The mailbox name, where the account's name or the server gives one besides the label.
    var mail: String {
        func local(_ address: String) -> String { String(address.split(separator: "@").first ?? "") }
        if let email = server?.email, !email.isEmpty, email != label { return local(email) }
        guard label != name, let tail = name.split(separator: "-", maxSplits: 1).last, tail.contains("@") else { return "" }
        return local(String(tail))
    }

    enum State { case fine, limited(Date), paused, off(String), failed, local }
    var state: State {
        guard let server else { return .local }
        if server.status == "error" { return .failed }
        if server.status != "active" { return .off(server.status == "disabled" || server.status == "inactive" ? "已停用" : server.status) }
        if let reset = server.rateLimitReset, reset > Date() { return .limited(reset) }
        return server.schedulable ? .fine : .paused
    }

    var platform: String? {
        guard let server, server.platform != "openai" else { return nil }
        return ["anthropic": "Anthropic", "gemini": "Gemini", "antigravity": "Antigravity"][server.platform] ?? server.platform
    }
    var plan: String? { server?.planType.map { $0.capitalized } }
    var expires: Date? { server?.subscriptionExpires ?? server?.expiresAt }
    /// Red in the last three days, orange in the last week.
    var expiryTint: Color? {
        guard let left = expires?.timeIntervalSinceNow else { return nil }
        return left < 3 * 86400 ? Palette.alarm : left < 7 * 86400 ? Palette.warn : nil
    }

    /// The row's second line: what is wrong with the account if something is, the day its subscription ends otherwise.
    @MainActor var line: (text: String, tint: Color?) {
        if gone { return (removedText, nil) }
        switch state {
        case .local: return ("本地 Key", nil)
        case .failed: return ("错误", Palette.alarm)
        case .limited(let reset): return ("限流中 · \(ResetText.moment(reset)) 恢复", Palette.warn)
        case .off(let text): return (text, nil)
        case .paused, .fine:
            return (expires.map { $0 < Date() ? "已过期" : SiteText.day($0) } ?? "", expiryTint)
        }
    }

    /// Out of the rotation — paused or switched off: its row goes grey.
    var idle: Bool {
        switch state {
        case .paused, .off: return true
        default: return false
        }
    }

    /// Whether the account serves the ChatGPT group; nil for a local key, or while no such group is known.
    @MainActor var inService: Bool? {
        guard let server, let group = AdminStore.shared.chatGPTGroupID else { return nil }
        return server.groupIDs.contains(group)
    }
}

/// One of an account's two lights, which keep their places beside its two lines. The upper one is the group:
/// black while the account is in ChatGPT, grey once it was taken out. The lower one is the last Ciallo: green for
/// 正常, yellow for 异常, a faint ring before any. A paused or switched-off account shows neither, unless it is
/// also out of the group, when only the grey stays.
struct VerdictDot: View {
    enum Slot { case group, verdict }
    let account: SiteAccount
    let slot: Slot
    private var checks = CheckStore.shared

    static let grey = Color(light: 0xAEAEB2, dark: 0x636366)
    static let yellow = Color(light: 0xF2B200, dark: 0xFFD23F)
    static let green = Color(light: 0x30B14F, dark: 0x3DD66B)

    init(account: SiteAccount, slot: Slot) { self.account = account; self.slot = slot }

    var body: some View {
        Group {
            switch slot {
            case .group:
                switch account.inService {
                case true? where !account.idle: Circle().fill(Color.primary)
                case false?: Circle().fill(Self.grey)
                default: Color.clear
                }
            case .verdict:
                if account.idle {
                    Color.clear
                } else {
                    switch checks.latest[account.name]?.verdict {
                    case .normal?: Circle().fill(Self.green)
                    case .abnormal?: Circle().fill(Self.yellow)
                    default: Circle().strokeBorder(Color.primary.opacity(0.25), lineWidth: 1.1)
                    }
                }
            }
        }
        .frame(width: 6, height: 6)
    }
}

/// How much of a window is left, as cells the way the Mac app's meters show it: lit cells are what remains,
/// neutral until it runs low. Every cell is the same size wherever the row sits, so the lists read alike.
struct QuotaCells: View {
    let window: ServerWindow?
    var count = 10

    var body: some View {
        let used = window.map { max(0, min(100, $0.utilization)) }
        let tint = QuotaLine.tint(used)
        let lit = used.map { Int(((100 - $0) / 100 * Double(count)).rounded()) } ?? 0
        HStack(spacing: 2) {
            ForEach(0..<count, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(index < lit ? tint.opacity(0.85) : Color.primary.opacity(0.1))
                    .frame(width: 3 * zoom, height: 7 * zoom)
            }
        }
    }
}

/// One window on a row: which window, its cells, and the share left as a number.
struct QuotaLine: View {
    let tag: String
    let window: ServerWindow?

    var body: some View {
        let used = window.map { max(0, min(100, $0.utilization)) }
        let tint = Self.tint(used)
        HStack(spacing: 7) {
            if !tag.isEmpty { Text(tag).font(.site(10.5)).foregroundStyle(.secondary).frame(width: 15 * zoom, alignment: .leading) }
            QuotaCells(window: window)
            Text(used.map { "\(Int((100 - $0).rounded()))%" } ?? "—").font(.site(11, .medium)).monospacedDigit()
                .foregroundStyle(used == nil ? Color.secondary : tint)
                .lineLimit(1).fixedSize().frame(width: 34 * zoom, alignment: .trailing)
        }
    }

    /// By how much is used: orange from 70% used (30% left), red from 90% (10% left).
    static func tint(_ used: Double?) -> Color {
        used.map { $0 >= 90 ? Palette.alarm : $0 >= 70 ? Palette.warn : Color.primary } ?? Color.primary
    }
}

/// A round button on a row: play for Ciallo, the fingerprint for a fingerprint check, a square while its check
/// runs. Drawn small; its tap area is a finger's size.
struct RowButton: View {
    let symbol: String
    let mine: Bool
    let enabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(mine ? Palette.ink : Color.primary.opacity(0.055))
                if mine {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(Palette.inkText).frame(width: 7 * zoom, height: 7 * zoom)
                } else {
                    Image(systemName: symbol).font(.system(size: (symbol == "play.fill" ? 8 : 10.5) * zoom)).foregroundStyle(.secondary)
                        .offset(x: symbol == "play.fill" ? 0.5 : 0)
                }
            }
            .frame(width: 22 * zoom, height: 22 * zoom)
            .padding(.horizontal, 5).padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, -5).padding(.vertical, -10)
        .disabled(!enabled && !mine)
        .opacity(enabled || mine ? 1 : 0.35)
    }
}

private struct AccountRow: View {
    let account: SiteAccount
    let open: Bool
    let collapse: () -> Void
    let marked: () -> Void
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared

    init(account: SiteAccount, open: Bool, collapse: @escaping () -> Void, marked: @escaping () -> Void) {
        self.account = account; self.open = open; self.collapse = collapse; self.marked = marked
    }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let preparing = account.server.map { checks.preparing.contains($0.id) } ?? false
        let queued = runner.waiting.contains(account.name)
        let busy = live.running || live.fingerprinting || preparing || queued
        let dim: Double = account.idle && !busy ? 0.4 : 1
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 7) {
                        VerdictDot(account: account, slot: .group)
                        let label = Text(account.label).font(.site(13.5, .semibold)).lineLimit(1).truncationMode(.middle)
                        // The mailbox name is shown whole or not at all: squeezed, it is a stray letter.
                        ViewThatFits(in: .horizontal) {
                            if !account.mail.isEmpty {
                                HStack(spacing: 7) {
                                    label
                                    Text(account.mail).font(.site(11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .fixedSize()
                            }
                            label
                        }
                        .opacity(dim)
                    }
                    HStack(spacing: 7) {
                        VerdictDot(account: account, slot: .verdict)
                        second(live, preparing, queued).font(.site(11)).monospacedDigit().lineLimit(1).opacity(dim)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                VStack(spacing: 7) {
                    if account.server != nil {
                        QuotaLine(tag: "5h", window: account.server?.fiveHour)
                        QuotaLine(tag: "7d", window: account.server?.sevenDay)
                    }
                }
                .frame(width: 112 * zoom)
                .opacity(dim)
                if account.checkable {
                    HStack(spacing: 5) {
                        RowButton(symbol: "play.fill", mine: live.running, enabled: !busy) {
                            live.running ? runner.stop() : runner.begin(account, .ciallo)
                        }
                        RowButton(symbol: "touchid", mine: live.fingerprinting, enabled: !busy && checks.hasFingerprintEnv) {
                            live.fingerprinting ? runner.stop() : runner.begin(account, .fingerprint)
                        }
                    }
                } else {
                    Color.clear.frame(width: 44 * zoom + 5, height: 22 * zoom)
                }
            }
            .padding(.vertical, 12).padding(.leading, 14).padding(.trailing, 12)
            .contentShape(Rectangle())
            .onTapGesture { SiteNav.shared.open(account.name) }
            if open {
                RowResult(account: account, marked: marked)
                    .padding(.leading, 27).padding(.trailing, 14).padding(.bottom, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: collapse)
                    .transition(.opacity)
            }
        }
    }

    @ViewBuilder private func second(_ live: CheckLive, _ preparing: Bool, _ queued: Bool) -> some View {
        if queued {
            Text("排队中").foregroundStyle(.secondary)
        } else if preparing {
            Text("正在开通 Key…").foregroundStyle(.secondary)
        } else if live.running {
            if live.reply.isEmpty { Text(live.phaseText + "…").foregroundStyle(.secondary) }
            else { Text(live.reply.replacingOccurrences(of: "\n", with: " ")).foregroundStyle(Color.primary) }
        } else if live.fingerprinting {
            Text("指纹采样 \(live.rounds.filter(\.done).count) / \(live.rounds.count)…").foregroundStyle(.secondary)
        } else {
            let line = account.line
            Text(line.text).foregroundStyle(line.tint ?? Color.secondary)
        }
    }
}

/// An open row: what the check last run leaves to judge — the Ciallo reply and its mark, or the fingerprint's
/// answer, never both (the other one is on the account's page).
private struct RowResult: View {
    let account: SiteAccount
    let marked: () -> Void
    private var checks = CheckStore.shared

    init(account: SiteAccount, marked: @escaping () -> Void) { self.account = account; self.marked = marked }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let record = checks.latestFingerprint[account.name]
        let ciallo = checks.latest[account.name]
        let showsFingerprint = live.lastFingerprint
            ?? (record != nil && (ciallo == nil || (record?.date ?? .distantPast) > (ciallo?.date ?? .distantPast)))
        VStack(alignment: .leading, spacing: 10) {
            if showsFingerprint {
                if live.fingerprinting { FingerprintProgress(live: live) }
                fingerprint(live, record)
            } else if live.running || live.error != nil || ciallo != nil {
                CheckReply(account: account, timed: false, marked: marked)
            } else {
                Text(account.checkable ? "还没有检测过" : "只支持 OpenAI 账号")
                    .font(.site(11)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func fingerprint(_ live: CheckLive, _ record: FingerprintRecord?) -> some View {
        Group {
            if live.fingerprinting {
                Text(checks.fingerprintStatus ?? "指纹采样中…").foregroundStyle(.secondary)
            } else if let error = live.fingerprintError ?? record?.error {
                Text("指纹失败：\(error)").foregroundStyle(Palette.warn)
            } else if let record, let text = SiteText.fingerprint(record) {
                Text("指纹 \(text)").foregroundStyle(record.match == false ? Palette.alarm : Color.secondary)
            }
        }
        .font(.site(11)).monospacedDigit().lineLimit(2).truncationMode(.middle)
    }
}

/// The last Ciallo reply (or the one coming in), how fast it came, and 正常 / 异常 to mark it.
struct CheckReply: View {
    let account: SiteAccount
    var marked: () -> Void = {}
    /// Whether the line of timings (首字 · 共 · when) is shown: on the account's page, not on the list.
    var timed = true
    private var checks = CheckStore.shared

    init(account: SiteAccount, timed: Bool = true, marked: @escaping () -> Void = {}) { self.account = account; self.timed = timed; self.marked = marked }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let record = checks.latest[account.name]
        let failure: String? = live.running ? nil
            : live.error ?? (record?.ok == false ? (record?.quota == true ? "分组额度用尽，不代表账号有问题。" : record?.error ?? "请求失败") : nil)
        let text = live.running ? (live.reply.isEmpty ? live.phaseText + "…" : live.reply) : failure ?? record?.reply ?? ""
        if live.running || failure != nil || record != nil {
            VStack(alignment: .leading, spacing: 10) {
                let bubble = Text(text.isEmpty ? " " : text)
                    .font(.site(12.5)).lineSpacing(2.5)
                    .foregroundStyle(failure != nil ? Palette.warn : live.running && live.reply.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(timed ? 12 : 5)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
                if timed { bubble.textSelection(.enabled) } else { bubble }
                if live.running {
                    if let first = live.firstToken { Text(String(format: "首字 %.1fs", first)).font(.site(11)).monospacedDigit().foregroundStyle(.secondary) }
                } else if live.error == nil, let record {
                    HStack(spacing: 6) {
                        if timed {
                            Text([record.first_token.map { String(format: "首字 %.1fs", $0) }, record.total.map { String(format: "共 %.1fs", $0) }, record.date.map(SiteText.ago)]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.site(11)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if record.ok {
                            MarkPill(value: "正常", record: record, marked: marked)
                            MarkPill(value: "异常", record: record, marked: marked)
                        }
                    }
                }
            }
        }
    }
}

struct MarkPill: View {
    let value: String
    let record: CheckRecord
    var marked: () -> Void = {}

    var body: some View {
        let on = record.mark == value
        Button {
            CheckStore.shared.mark(record, on ? nil : value)
            if !on { marked() }
        } label: {
            Text(value).font(.site(11, on ? .semibold : .regular))
                .foregroundStyle(on ? (value == "异常" ? Color.white : Palette.inkText) : Color.primary)
                .padding(.horizontal, 11 * zoom).padding(.vertical, 3 * zoom)
                .background(Capsule().fill(on ? (value == "异常" ? Palette.alarm : Palette.ink) : Color.clear))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(on ? 0 : 0.22)))
                .padding(.vertical, 8).padding(.horizontal, 2)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8).padding(.horizontal, -2)
    }
}

/// The three sampling rounds of a fingerprint check as three hairlines filling up.
struct FingerprintProgress: View {
    let live: CheckLive

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Array(live.rounds.enumerated()), id: \.offset) { _, round in
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.primary.opacity(0.08))
                        Capsule().fill(round.failed ? Palette.warn : Color.primary)
                            .frame(width: geo.size.width * (round.done ? 1 : min(1, Double(round.count) / Double(max(round.expected, 1)))))
                    }
                }
                .frame(height: 3)
            }
        }
        .frame(height: 6)
        .animation(.easeOut(duration: 0.2), value: live.rounds)
    }
}
