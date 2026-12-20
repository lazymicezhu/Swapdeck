import SwiftUI
import AppKit

/// 站点 (Dev edition), in the small window: every upstream account as one row of the same sheet — what it is, how
/// much of its 5-hour and 7-day windows is used — with a Ciallo and a fingerprint button. A row opens in place
/// only for what a check needs: the reply and its mark. Everything else (the server's load, users, requests, an
/// account's resets and history) is in the 站点详情 window that 详情 opens. No account is drawn differently from
/// the others: colour appears only where something is wrong.
struct SitePage: View {
    @State private var signingIn = false
    @State private var confirmCleanup = false
    @State private var opened: Set<String> = []
    /// Rows a finished check opened by itself: they close again once the reply is marked.
    @State private var auto: Set<String> = []
    /// `-site.open 0` on the command line keeps that row open, for screenshots.
    private let pinned = Int(UserDefaults.standard.string(forKey: "site.open") ?? "")
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared
    private var selection = SiteSelection.shared

    var body: some View {
        let all = SiteAccount.all, removed = SiteAccount.removed
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header(all)
                if all.isEmpty && removed.isEmpty { SiteEmpty().padding(.top, 28) } else { list(all, removed).padding(.top, 12) }
            }
            .padding(.horizontal, 18).padding(.top, 6).padding(.bottom, WindowManager.dockClear)
        }
        .scrollIndicators(.never)
        // A click anywhere a button or a row does not take folds every open row away.
        .contentShape(Rectangle())
        .onTapGesture(perform: collapse)
        .siteManagement(signingIn: $signingIn, confirmCleanup: $confirmCleanup)
        .onChange(of: selection.foldTick) { _, _ in collapse() }
        .background(OpenOnFinish(opened: $opened, auto: $auto))
        .task {
            // Read once; after that a finished check and the refresh button read them again, not opening the page.
            if !checks.loaded { await checks.load() }
        }
    }

    private func header(_ all: [SiteAccount]) -> some View {
        let state = SiteStatus.current
        return HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 3) {
                Text(Sub2API.site.host ?? "站点").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                if !state.text.isEmpty {
                    Text(state.text).font(.system(size: 11)).monospacedDigit().lineLimit(1)
                        .foregroundStyle(state.tint ?? Color.secondary)
                }
            }
            .help(state.help)
            Spacer(minLength: 8)
            if admin.signedIn || !all.isEmpty {
                LeadButton(title: selection.expanded ? "收起" : "详情", quiet: true) {
                    selection.expanded ? SiteWindow.shared.close() : SiteWindow.shared.show()
                }
                .help(selection.expanded ? "收起右边的详情" : "向右展开窗口，看服务器负载、用户用量、每个账号的重置时间和检测记录")
            }
            SiteLead(all: all) { signingIn = true }
            if !all.isEmpty { SiteManageMenu(all: all, signingIn: $signingIn, confirmCleanup: $confirmCleanup, bare: true) }
        }
        .padding(.horizontal, 2)
    }

    /// Split by the ChatGPT group once it is known: 接单中 first, then 暂停接单 (taken out of it), then 已移除.
    /// Before that — signed out, or no such group — one list without headings.
    private func list(_ all: [SiteAccount], _ removed: [SiteAccount]) -> some View {
        let grouped = admin.signedIn && admin.chatGPTGroupID != nil
        let serving = grouped ? all.filter { $0.inService != false } : all
        let paused = grouped ? all.filter { $0.inService == false } : []
        return VStack(alignment: .leading, spacing: 18) {
            if grouped {
                FoldSection(title: "接单中", count: serving.count, key: "site.serving.open", initially: true,
                            help: "在 ChatGPT 分组里、接用户请求的账号") {
                    rows(serving, pins: true)
                }
                if !paused.isEmpty {
                    FoldSection(title: "暂停接单", count: paused.count, key: "site.paused.open", initially: true,
                                help: "已移出 ChatGPT 分组：不接用户的请求，5 小时和周用量的自动暂停已关掉") {
                        rows(paused, pins: false)
                    }
                }
            } else if !serving.isEmpty {
                SiteSheet { rows(serving, pins: true) }
            }
            if !removed.isEmpty { RemovedGroup(accounts: removed) }
            if !admin.signedIn {
                Text(admin.checking ? "正在连接服务器…" : "还没有连接服务器：这里只有本机留着检测 Key 的账号。")
                    .font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 2).padding(.top, -10)
            }
        }
    }

    @ViewBuilder private func rows(_ accounts: [SiteAccount], pins: Bool) -> some View {
        ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
            if index > 0 { Hairline() }
            row(account, pin: pins && pinned == index)
        }
    }

    private func row(_ account: SiteAccount, pin: Bool) -> some View {
        AccountRow(account: account, open: opened.contains(account.name) || pin,
                   toggle: { toggle(account.name) }, collapse: collapse, marked: { settle(account.name) })
            .background(selection.expanded && selection.account == account.name ? Color.primary.opacity(0.05) : Color.clear)
            .contextMenu { SiteAccountMenu(account: account) }
    }

    /// With 详情 open a row picks what it shows (the same row again: back to 概览); otherwise it opens its last
    /// result alone, every other row folding away — or, open already, it folds with them.
    private func toggle(_ name: String) {
        if selection.expanded {
            selection.account = selection.account == name ? nil : name
            return
        }
        let was = opened.contains(name)
        auto.removeAll()
        withAnimation(.snappy(duration: 0.24)) { opened = was ? [] : [name] }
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

/// Opens a row whose check just ended. Watching `live` here rather than in the page keeps every step of a check
/// from drawing the whole page again.
private struct OpenOnFinish: View {
    @Binding var opened: Set<String>
    @Binding var auto: Set<String>
    private var checks: CheckStore { .shared }

    init(opened: Binding<Set<String>>, auto: Binding<Set<String>>) { _opened = opened; _auto = auto }

    var body: some View {
        Color.clear.onChange(of: checks.live) { old, new in
            guard !SiteRunner.shared.quiet else { return }
            for (name, now) in new where !opened.contains(name) {
                let before = old[name] ?? CheckLive()
                guard (before.running && !now.running) || (before.fingerprinting && !now.fingerprinting) else { continue }
                auto.insert(name)
                withAnimation(.snappy(duration: 0.24)) { _ = opened.insert(name) }
            }
        }
    }
}

/// What the 站点 tab's toast shows.
@MainActor var siteMessage: String? { CheckStore.shared.message ?? AdminStore.shared.message }

// MARK: Running checks

/// The checks started from either window: one account's, or 全部检测's batch. They run on the server, which
/// opens a key first for an account without one.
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
        // One account's check is not 全部检测's: a batch that ended must not count it.
        batch = []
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

// MARK: Shared by both windows

/// The site's state in a few words — nothing while it runs normally — and the details for a tooltip.
@MainActor
enum SiteStatus {
    static var current: (text: String, tint: Color?, help: String) {
        let admin = AdminStore.shared
        guard admin.signedIn else { return (admin.checking ? "正在连接…" : "未连接", nil, "") }
        guard let o = admin.overview else { return (admin.overviewNote ?? (admin.refreshing ? "读取中…" : "已连接"), nil, "") }
        let broken = o.dbOK == false || o.redisOK == false
        let help = [
            o.healthScore.map { "健康分 \($0)" },
            "数据库\(o.dbOK == false ? "异常" : "正常")，Redis \(o.redisOK == false ? "异常" : "正常")",
            o.memoryUsedMB.flatMap { used in o.memoryTotalMB.map { String(format: "内存 %.1f / %.1f GB", Double(used) / 1024, Double($0) / 1024) } },
            o.qps.map { String(format: "QPS %.1f", $0) + (o.qpsPeak.map { String(format: "，峰值 %.1f", $0) } ?? "") },
            o.queueDepth.map { "排队 \($0)" },
            admin.overviewNote,
        ]
        return (broken ? "依赖异常" : "", broken ? Palette.alarm : nil, help.compactMap { $0 }.joined(separator: "\n"))
    }
}

/// The page's one dark thing: check every account, or stop the checks that are running.
struct SiteLead: View {
    let all: [SiteAccount]
    let connect: () -> Void
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared

    init(all: [SiteAccount], connect: @escaping () -> Void) { self.all = all; self.connect = connect }

    var body: some View {
        let active = runner.active
        if !admin.signedIn && all.isEmpty {
            if !admin.checking { LeadButton(title: "连接服务器", quiet: false, action: connect) }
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
                .help("对接单中的每个 OpenAI 账号做一次 Ciallo 检测（暂停接单的不测）；还没有检测 Key 的会先在服务器上开通")
        }
    }
}

/// Everything that is not a single account's: behind the model the checks ask for.
struct SiteManageMenu: View {
    let all: [SiteAccount]
    @Binding var signingIn: Bool
    @Binding var confirmCleanup: Bool
    /// Only the dots, without the model the checks ask for.
    let bare: Bool
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared

    init(all: [SiteAccount], signingIn: Binding<Bool>, confirmCleanup: Binding<Bool>, bare: Bool = false) {
        self.all = all; _signingIn = signingIn; _confirmCleanup = confirmCleanup; self.bare = bare
    }

    var body: some View {
        Menu {
            // Only those in the ChatGPT group, as 全部检测.
            let serving = all.filter { $0.inService != false }
            Button("全部指纹检测") { SiteRunner.shared.checkAll(serving, .fingerprint) }
                .disabled(!checks.hasFingerprintEnv || checks.busy || !serving.contains(where: \.checkable))
            if !checks.hasFingerprintEnv {
                Button(checks.installing ? "正在安装指纹环境…" : "安装指纹环境") { Task { await checks.installFingerprintEnv() } }
                    .disabled(checks.installing)
            }
            Divider()
            Button("导出记录") { Task { await checks.exportCSV() } }.disabled(checks.history.isEmpty)
            if admin.signedIn {
                Button("清理检测 Key…") { confirmCleanup = true }.disabled(checks.busy)
                Divider()
                Button("退出管理员\(admin.email.map { "（\(Sub2API.shortName($0))）" } ?? "")") { admin.signOut() }
            } else {
                Divider()
                Button("连接服务器…") { signingIn = true }
            }
        } label: {
            HStack(spacing: 5) {
                if !bare { Text("\(checks.model) · \(checks.effort)").monospacedDigit() }
                Image(systemName: "ellipsis").font(.system(size: 10, weight: .semibold))
            }
            .frame(minHeight: 14).contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help(bare ? "批量和管理；Ciallo 检测用 \(checks.model) · \(checks.effort)" : "Ciallo 检测用的模型和推理强度；点开是批量和管理")
    }
}

/// A row's right-click menu, the same in both windows: in or out of the ChatGPT group, and deleting.
struct SiteAccountMenu: View {
    let account: SiteAccount

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        if let server = account.server, AdminStore.shared.signedIn {
            if let serving = account.inService {
                Button(serving ? "移出 ChatGPT 分组" : "放回 ChatGPT 分组") {
                    Task {
                        if let error = await AdminStore.shared.setInChatGPT(server, !serving) { AdminStore.shared.message = error }
                    }
                }
                .help(serving ? "不再接用户的请求，并关掉 5 小时和周用量的自动暂停，方便检测" : "重新接用户的请求，自动暂停恢复原来的阈值")
            }
            Button("从服务器删除…", role: .destructive) { confirmDelete() }
        }
    }

    /// Asked in a sheet-less alert, so the question shows once whichever window the menu came from.
    private func confirmDelete() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "从服务器删除「\(account.label)」？"
        alert.informativeText = "会在 \(Sub2API.site.host ?? "站点") 上删除这个上游账号，连同为检测它开的分组和 Key，并去掉这里的检测 Key。"
            + "用户将不再经它请求，删除后不能恢复。本机的检测记录和标记保留。"
        alert.addButton(withTitle: "删除").hasDestructiveAction = true
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let account = account
        Task { await CheckStore.shared.deleteAccount(account) }
    }
}

extension View {
    /// The admin sign-in and the clean-up question, wherever the menu that asks for them is.
    func siteManagement(signingIn: Binding<Bool>, confirmCleanup: Binding<Bool>) -> some View {
        sheet(isPresented: signingIn) { AdminLoginSheet() }
            .confirmationDialog("清理检测用的分组和 Key？", isPresented: confirmCleanup) {
                Button("清理", role: .destructive) { Task { await CheckStore.shared.removeServerKeys() } }
                Button("取消", role: .cancel) {}
            } message: {
                Text("会删除服务器上名字以 \(AdminStore.prefix) 开头的分组和你名下同名的 Key，并把这些 Key 从这里去掉。检测记录和标记不受影响，下次检测会重新开通。")
            }
    }
}

struct SiteEmpty: View {
    private var admin = AdminStore.shared
    private var checks = CheckStore.shared

    var body: some View {
        Text(admin.checking || admin.refreshing || !checks.loaded ? "读取中…"
             : admin.signedIn ? "服务器上还没有账号。"
             : "用站点管理员账号连接后，这里是每个上游账号的额度\n和到期时间；点一下就能做 Ciallo 和指纹检测。\n服务器负载和用户用量在「详情」里。")
            .font(.system(size: 12)).lineSpacing(4).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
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
            Text(title).font(.system(size: 11.5, weight: .semibold)).monospacedDigit()
                .foregroundStyle(quiet ? Color.primary : Palette.inkText)
                .padding(.horizontal, 13).padding(.vertical, 5)
                .background(Capsule().fill(quiet ? Color.primary.opacity(0.06) : Palette.ink))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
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
        .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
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
            .font(.system(size: 11.5, weight: .semibold))
            .foregroundStyle(enabled ? Palette.link : Color.secondary)
            .disabled(!enabled)
            .fixedSize()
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

    static func fingerprintHelp(_ record: FingerprintRecord) -> String {
        var lines = ["请求的模型：\(record.model ?? "—")"]
        lines += (record.candidates ?? []).prefix(5).map { "\($0.name)  \(percent($0.probability ?? 0))" }
        if let warning = record.warning, !warning.isEmpty { lines.append(warning) }
        return lines.joined(separator: "\n")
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

extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}

// MARK: One account

/// One row: an account on the server, a key kept here for checks, or both.
struct SiteAccount: Identifiable {
    let name: String
    let server: ServerAccount?
    let key: CheckKey?
    /// Gone from the server, kept here only for its records: when that was seen (nil when it went before Swapdeck looked).
    var removed: Date?? = nil
    /// The name its records last gave it, for an account that has neither a server row nor a key.
    var recorded: String? = nil
    var id: String { name }
    var gone: Bool { removed != nil }

    /// The server's accounts, then the keys kept here for accounts the server does not list. Once the server's
    /// accounts are read, a key whose account is not among them belongs to 已移除 instead.
    @MainActor static var all: [SiteAccount] {
        let admin = AdminStore.shared, checks = CheckStore.shared
        let keys = Dictionary(checks.keys.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        let onServer = admin.accounts.map { SiteAccount(name: $0.name, server: $0, key: keys[$0.name]) }
        if RemovedAccounts.known { return onServer }
        let names = Set(admin.accounts.map(\.name))
        return onServer + checks.keys.filter { !names.contains($0.name) }.map { SiteAccount(name: $0.name, server: nil, key: $0) }
    }

    /// 已移除: accounts with a key or records here that the server, read in full, no longer lists. Newest gone first.
    @MainActor static var removed: [SiteAccount] {
        guard RemovedAccounts.known else { return [] }
        let checks = CheckStore.shared, store = RemovedAccounts.shared
        let keys = Dictionary(checks.keys.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        return RemovedAccounts.names.map { name in
            SiteAccount(name: name, server: nil, key: keys[name], removed: .some(store.since(name)), recorded: checks.recordedLabels[name])
        }
        .sorted { ($0.removed??.timeIntervalSince1970 ?? 0, $0.lastSeen?.timeIntervalSince1970 ?? 0, $1.name) > ($1.removed??.timeIntervalSince1970 ?? 0, $1.lastSeen?.timeIntervalSince1970 ?? 0, $0.name) }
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
    /// The whole address, for the details window.
    var address: String? {
        if let email = server?.email, !email.isEmpty { return email }
        guard let tail = name.split(separator: "-", maxSplits: 1).last, tail.contains("@") else { return nil }
        return String(tail)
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

/// How much of a window is left, as cells the way the switcher's meters show it: lit cells are what remains, neutral
/// until it runs low. Every cell is the same size wherever the row sits, so the lists read alike.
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
                    .frame(width: 3, height: 7)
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
            if !tag.isEmpty { Text(tag).font(.system(size: 10.5)).foregroundStyle(.secondary).frame(width: 15, alignment: .leading) }
            QuotaCells(window: window)
            Text(used.map { "\(Int((100 - $0).rounded()))%" } ?? "—").font(.system(size: 11, weight: .medium)).monospacedDigit()
                .foregroundStyle(used == nil ? Color.secondary : tint)
                .lineLimit(1).fixedSize().frame(width: 34, alignment: .trailing)
        }
    }

    /// By how much is used: orange from 70% used (30% left), red from 90% (10% left).
    static func tint(_ used: Double?) -> Color {
        used.map { $0 >= 90 ? Palette.alarm : $0 >= 70 ? Palette.warn : Color.primary } ?? Color.primary
    }
}

/// A round button on a row: play for Ciallo, the fingerprint for a fingerprint check, a square while its check runs.
struct RowButton: View {
    let symbol: String
    let mine: Bool
    let enabled: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(mine ? Palette.ink : Color.primary.opacity(0.055))
                if mine {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous).fill(Palette.inkText).frame(width: 7, height: 7)
                } else {
                    Image(systemName: symbol).font(.system(size: symbol == "play.fill" ? 8 : 10.5)).foregroundStyle(.secondary)
                        .offset(x: symbol == "play.fill" ? 0.5 : 0)
                }
            }
            .frame(width: 22, height: 22)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled && !mine)
        .opacity(enabled || mine ? 1 : 0.35)
        .help(help)
    }
}

private struct AccountRow: View {
    let account: SiteAccount
    let open: Bool
    let toggle: () -> Void
    let collapse: () -> Void
    let marked: () -> Void
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared

    init(account: SiteAccount, open: Bool, toggle: @escaping () -> Void, collapse: @escaping () -> Void, marked: @escaping () -> Void) {
        self.account = account; self.open = open; self.toggle = toggle; self.collapse = collapse; self.marked = marked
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
                        let label = Text(account.label).font(.system(size: 13.5, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                        // The mailbox name is shown whole or not at all: squeezed, it is a stray letter.
                        ViewThatFits(in: .horizontal) {
                            if !account.mail.isEmpty {
                                HStack(spacing: 7) {
                                    label
                                    Text(account.mail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .fixedSize()
                            }
                            label
                        }
                        .opacity(dim)
                    }
                    HStack(spacing: 7) {
                        VerdictDot(account: account, slot: .verdict)
                        second(live, preparing, queued).font(.system(size: 11)).monospacedDigit().lineLimit(1).opacity(dim)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(account.name)
                VStack(spacing: 7) {
                    if account.server != nil {
                        QuotaLine(tag: "5h", window: account.server?.fiveHour)
                        QuotaLine(tag: "7d", window: account.server?.sevenDay)
                    }
                }
                .frame(width: 112)
                .opacity(dim)
                .help(quotaHelp)
                if account.checkable {
                    HStack(spacing: 5) {
                        RowButton(symbol: "play.fill", mine: live.running, enabled: !busy,
                                  help: live.running ? "停止正在进行的检测" : "Ciallo 检测这个账号") {
                            live.running ? runner.stop() : runner.begin(account, .ciallo)
                        }
                        RowButton(symbol: "touchid", mine: live.fingerprinting, enabled: !busy && checks.hasFingerprintEnv,
                                  help: live.fingerprinting ? "停止正在进行的检测"
                                      : checks.hasFingerprintEnv ? "指纹检测这个账号" : "还没有安装指纹环境：在「账号」右边的菜单里安装") {
                            live.fingerprinting ? runner.stop() : runner.begin(account, .fingerprint)
                        }
                    }
                } else {
                    Color.clear.frame(width: 49, height: 22)
                }
            }
            .padding(.vertical, 12).padding(.leading, 14).padding(.trailing, 12)
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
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

    private var quotaHelp: String {
        func line(_ label: String, _ window: ServerWindow?) -> String? {
            guard let window else { return nil }
            let left = Int((100 - max(0, min(100, window.utilization))).rounded())
            return "\(label)剩余 \(left)%" + (window.resetsAt.map { $0 > Date() ? "，\(ResetText.countdown(to: $0))后重置" : "" } ?? "")
        }
        return [line("5 小时", account.server?.fiveHour), line("7 天", account.server?.sevenDay)].compactMap { $0 }.joined(separator: "\n")
    }
}

/// An open row: what the check last run leaves to judge — the Ciallo reply and its mark, or the fingerprint's
/// answer, never both (the other one is in 详情).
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
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func fingerprint(_ live: CheckLive, _ record: FingerprintRecord?) -> some View {
        Group {
            if live.fingerprinting {
                Text(checks.fingerprintStatus ?? "指纹采样中…").foregroundStyle(.secondary)
            } else if let error = live.fingerprintError ?? record?.error {
                Text("指纹失败：\(error)").foregroundStyle(Palette.warn).help(error)
            } else if let record, let text = SiteText.fingerprint(record) {
                Text("指纹 \(text)").foregroundStyle(record.match == false ? Palette.alarm : Color.secondary)
                    .help(SiteText.fingerprintHelp(record))
            }
        }
        .font(.system(size: 11)).monospacedDigit().lineLimit(1).truncationMode(.middle)
    }
}

/// The last Ciallo reply (or the one coming in), how fast it came, and 正常 / 异常 to mark it.
struct CheckReply: View {
    let account: SiteAccount
    /// Whether the line of timings (首字 · 共 · when) is shown: in the detail window, not on the page.
    var timed = true
    var marked: () -> Void = {}
    private var checks: CheckStore { .shared }

    var body: some View {
        let live = checks.live[account.name] ?? CheckLive()
        let record = checks.latest[account.name]
        let failure: String? = live.running ? nil
            : live.error ?? (record?.ok == false ? (record?.quota == true ? "分组额度用尽，不代表账号有问题。" : record?.error ?? "请求失败") : nil)
        let text = live.running ? (live.reply.isEmpty ? live.phaseText + "…" : live.reply) : failure ?? record?.reply ?? ""
        if live.running || failure != nil || record != nil {
            VStack(alignment: .leading, spacing: 10) {
                Text(text.isEmpty ? " " : text)
                    .font(.system(size: 12.5)).lineSpacing(2.5)
                    .foregroundStyle(failure != nil ? Palette.warn : live.running && live.reply.isEmpty ? Color.secondary : Color.primary)
                    .lineLimit(5).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.05)))
                    .help(text)
                if live.running {
                    if let first = live.firstToken { Text(String(format: "首字 %.1fs", first)).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary) }
                } else if live.error == nil, let record {
                    HStack(spacing: 6) {
                        if timed {
                            Text([record.first_token.map { String(format: "首字 %.1fs", $0) }, record.total.map { String(format: "共 %.1fs", $0) }, record.date.map(SiteText.ago)]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                                .help([[record.model, record.effort].compactMap { $0 }.joined(separator: " · "), record.exitText.map { "时区 " + $0 }]
                                    .compactMap { $0 }.joined(separator: "\n"))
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
            Text(value).font(.system(size: 11, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? (value == "异常" ? Color.white : Palette.inkText) : Color.primary)
                .padding(.horizontal, 11).padding(.vertical, 3)
                .background(Capsule().fill(on ? (value == "异常" ? Palette.alarm : Palette.ink) : Color.clear))
                .overlay(Capsule().strokeBorder(Color.primary.opacity(on ? 0 : 0.22)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(on ? "再点一次清除标记" : "把这次回复标为\(value)")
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

// MARK: Sign in

/// The site admin's sign-in, in the same ink card as the relay's. A Codex relay sign-in that is the admin is
/// picked up without this.
struct AdminLoginSheet: View {
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var tempToken: String?
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    private var ready: Bool {
        tempToken != nil ? code.trimmingCharacters(in: .whitespaces).count == 6 : !email.trimmingCharacters(in: .whitespaces).isEmpty && !password.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(Sub2API.site.host ?? "站点").font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
            Text(tempToken != nil ? "两步验证" : "管理员登录").font(.system(size: 16, weight: .semibold)).padding(.top, 3)
            if tempToken == nil {
                FormField("用户名") { TextField("", text: $email) }
                FormField("密码") { SecureField("", text: $password) }
            } else {
                FormField("验证码") { TextField("", text: $code) }
            }
            if let error {
                Text(error).font(.system(size: 11.5)).foregroundStyle(Palette.alarm).padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                if busy { ProgressView().controlSize(.small).tint(Palette.inkText) }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Palette.inkMuted)
                    .keyboardShortcut(.cancelAction)
                Button(action: submit) {
                    Text("登录")
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.ink)
                        .padding(.horizontal, 18).padding(.vertical, 7)
                        .background(Capsule().fill(Palette.inkText))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready || busy)
                .opacity(!ready || busy ? 0.4 : 1)
            }
            .padding(.top, 22)
        }
        .foregroundStyle(Palette.inkText)
        .tint(Palette.inkText)
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.ink)
        .frame(width: 360)
        .presentationBackground(Palette.ink)
        .animation(.snappy(duration: 0.22), value: tempToken)
        .animation(.snappy(duration: 0.22), value: error)
    }

    private func submit() {
        guard ready, !busy else { return }
        busy = true; error = nil
        Task {
            defer { busy = false }
            let step = if let tempToken { await AdminStore.shared.signIn(tempToken: tempToken, code: code) }
                       else { await AdminStore.shared.signIn(email: email, password: password) }
            switch step {
            case .done: dismiss()
            case .needsCode(let temp): tempToken = temp
            case .failed(let message): error = message
            }
        }
    }
}
