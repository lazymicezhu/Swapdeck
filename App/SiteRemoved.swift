import SwiftUI
import AppKit
import Observation

/// 已移除: accounts the server no longer lists but that left a key or records here. Only judged once the server's
/// accounts were read in full and the records here are loaded, so a slow or failed read never moves anything.
/// When each was first seen gone is kept; those gone before Swapdeck first looked have no date.
@Observable @MainActor
final class RemovedAccounts {
    static let shared = RemovedAccounts()
    private static let datesKey = "site.removed", seededKey = "site.removed.seeded"

    /// Name → when seen gone; 0 for "before Swapdeck looked".
    private var dates: [String: Double]

    private init() { dates = UserDefaults.standard.dictionary(forKey: Self.datesKey) as? [String: Double] ?? [:] }

    /// Whether what is on the server and what is here are both known, so 已移除 can be told.
    static var known: Bool {
        let admin = AdminStore.shared
        return admin.signedIn && admin.accountsRead && CheckStore.shared.loaded
    }

    /// Names with a key, check or fingerprint here that the server does not list.
    static var names: Set<String> {
        guard known else { return [] }
        let checks = CheckStore.shared
        let here = Set(checks.keys.map(\.name)).union(checks.history.map(\.account)).union(checks.fingerprints.map(\.account))
        return here.subtracting(AdminStore.shared.accounts.map(\.name))
    }

    func since(_ name: String) -> Date? { dates[name].flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil } }

    /// Dates the newly gone, forgets those back on the server or with nothing left here.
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

    /// Asks, then deletes for good everything kept here for these accounts.
    static func confirmForget(_ accounts: [SiteAccount]) {
        guard !accounts.isEmpty else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = accounts.count == 1 ? "彻底删除「\(accounts[0].label)」的记录？" : "彻底删除 \(accounts.count) 个已移除账号的记录？"
        alert.informativeText = "会删掉本机为它留着的检测 Key、Ciallo 记录、指纹记录和标记，泳道图里也不再有它。删除前各留一份备份文件。"
        alert.addButton(withTitle: "删除")
        alert.addButton(withTitle: "取消")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let names = accounts.map(\.name)
        if let open = SiteSelection.shared.account, names.contains(open) { SiteSelection.shared.account = nil }
        Task { await CheckStore.shared.forget(names) }
    }
}

extension SiteAccount {
    /// 已于 12/3 移除; for one gone before Swapdeck looked, when it was last checked.
    @MainActor var removedText: String {
        if let since = removed ?? nil { return "已于 \(SiteText.day(since)) 移除" }
        return lastSeen.map { "已移除 · 最后检测 \(SiteText.day($0))" } ?? "已移除"
    }
}

/// One part of the 站点 list: a heading on the window's grey — an arrow, the name, how many — and its rows on a
/// sheet of their own under it, which the heading folds away. Whether it is open is kept under `key`.
struct FoldSection<Rows: View>: View {
    let title: String
    let count: Int
    var note: String? = nil
    let help: String
    @AppStorage private var open: Bool
    @ViewBuilder let rows: Rows

    init(title: String, count: Int, note: String? = nil, key: String, initially: Bool, help: String, @ViewBuilder rows: () -> Rows) {
        self.title = title; self.count = count; self.note = note; self.help = help
        _open = AppStorage(wrappedValue: initially, key)
        self.rows = rows()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                    Text(title).fontWeight(.semibold).foregroundStyle(.secondary)
                    Text("· \(count)").foregroundStyle(.tertiary)
                    Spacer(minLength: 8)
                    if open, let note { Text(note).foregroundStyle(.tertiary) }
                }
                .font(.system(size: 11)).monospacedDigit()
                .padding(.horizontal, 2).padding(.bottom, open ? 7 : 0)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(open ? "收起\(title)" : help)
            if open {
                SiteSheet { rows }.transition(.opacity)
            }
        }
    }
}

/// The foot of the 站点 list: 已移除 · N, folded at first, the gone accounts under it a step fainter.
struct RemovedGroup: View {
    let accounts: [SiteAccount]
    private var selection = SiteSelection.shared

    init(accounts: [SiteAccount]) { self.accounts = accounts }

    var body: some View {
        FoldSection(title: "已移除", count: accounts.count, note: "只看记录", key: "site.removed.open", initially: false,
                    help: "服务器上已经没有、本机还留着记录的账号") {
            ForEach(Array(accounts.enumerated()), id: \.element.id) { index, account in
                if index > 0 { Hairline() }
                RemovedRow(account: account)
                    .background(selection.expanded && selection.account == account.name ? Color.primary.opacity(0.05) : Color.clear)
                    .contextMenu { RemovedMenu(account: account) }
            }
        }
    }
}

/// One gone account: a dashed ring where the group light was, its last Ciallo below, when it went, no quota or checks.
/// A click opens its records to the right.
private struct RemovedRow: View {
    let account: SiteAccount
    private var checks = CheckStore.shared
    private var selection = SiteSelection.shared

    init(account: SiteAccount) { self.account = account }

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Circle().strokeBorder(Color.primary.opacity(0.5), style: StrokeStyle(lineWidth: 1.1, dash: [1.6, 1.3]))
                        .frame(width: 6, height: 6)
                    Text(account.label).font(.system(size: 13.5, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    if !account.mail.isEmpty {
                        Text(account.mail).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                HStack(spacing: 7) {
                    verdict.frame(width: 6, height: 6)
                    Text(account.removedText).font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .opacity(0.45)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 12).padding(.leading, 14).padding(.trailing, 12)
        .contentShape(Rectangle())
        .help(account.name)
        .onTapGesture {
            if selection.expanded { selection.account = selection.account == account.name ? nil : account.name }
            else { SiteWindow.shared.show(account.name) }
        }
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

    var body: some View {
        Button("看记录") { SiteWindow.shared.show(account.name) }
        Button("拷贝名称") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(account.name, forType: .string)
        }
        Divider()
        Button("彻底删除记录…", role: .destructive) { RemovedAccounts.confirmForget([account]) }
        let all = SiteAccount.removed
        if all.count > 1 {
            Button("删除全部 \(all.count) 个已移除账号的记录…", role: .destructive) { RemovedAccounts.confirmForget(all) }
        }
    }
}
