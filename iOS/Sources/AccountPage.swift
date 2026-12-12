import SwiftUI

/// One account, pushed in from a row on the list, or 概览's table or lanes: the Mac app's account pane top to
/// bottom — its subscription and usage, its two windows large, 用量, its check lane, 用量明细, Ciallo and 指纹.
struct AccountPage: View {
    let name: String
    private var checks = CheckStore.shared
    private var runner = SiteRunner.shared
    private var history = UsageHistory.shared
    @State private var allCiallo = false
    @State private var allFingerprints = false
    /// The fingerprint whose candidates are open.
    @State private var openFingerprint: String?

    init(name: String) { self.name = name }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let account = SiteAccount.named(name) {
                    content(account)
                } else {
                    PageTitle(title: name, note: "这个账号已经不在列表里了")
                }
            }
            .padding(.horizontal, 18).padding(.top, 4).padding(.bottom, 44)
        }
        .sitePage(SiteAccount.named(name)?.label ?? name)
    }

    @ViewBuilder private func content(_ account: SiteAccount) -> some View {
        let live = checks.live[account.name] ?? CheckLive()
        heading(account, live)
        if let server = account.server {
            facts(account, server).padding(.top, 22)
            HStack(spacing: 12) {
                WindowCard(title: "5 小时", window: server.fiveHour)
                WindowCard(title: "7 天", window: server.sevenDay)
            }
            .padding(.top, 14)
            UsageOverview(records: history.records(for: server.id)).padding(.top, 26)
        }
        if account.checkable || account.gone {
            CheckLanes(accounts: [account], opens: false, until: account.gone ? account.lastSeen : nil).padding(.top, 26)
        }
        if let server = account.server {
            UsageDetails(records: history.records(for: server.id)).padding(.top, 26)
        }
        ciallo(account, live).padding(.top, 26)
        fingerprint(account, live).padding(.top, 26)
        if account.gone {
            HStack(spacing: 12) {
                Text("不会再检测，也没有配额").font(.site(11)).foregroundStyle(.tertiary)
                Spacer(minLength: 8)
                Button { SiteAsk.shared.forget = [account] } label: {
                    Text("彻底删除记录").font(.site(12, .medium)).foregroundStyle(Palette.alarm)
                        .padding(.horizontal, 12 * zoom).padding(.vertical, 4 * zoom)
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Palette.alarm.opacity(0.45), lineWidth: 0.5))
                        .padding(.vertical, 8)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -8)
            }
            .padding(.top, 22).padding(.horizontal, 2)
        }
    }

    // MARK: Heading

    private func heading(_ account: SiteAccount, _ live: CheckLive) -> some View {
        let preparing = account.server.map { checks.preparing.contains($0.id) } ?? false
        let busy = live.running || live.fingerprinting || preparing || runner.waiting.contains(account.name)
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 9) {
                    Text(account.label).font(.site(20, .semibold)).tracking(-0.2)
                        .lineLimit(1).minimumScaleFactor(0.75).textSelection(.enabled)
                    RefreshRing()
                }
                if account.gone {
                    Text(goneTag(account)).font(.site(11)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.85)
                        .padding(.horizontal, 9).padding(.vertical, 2.5)
                        .background(Capsule().fill(Color.primary.opacity(0.07)))
                        .padding(.top, 3)
                }
            }
            Spacer(minLength: 8)
            if account.checkable {
                LeadButton(title: live.running ? "停止" : "Ciallo", quiet: live.running) {
                    live.running ? runner.stop() : runner.begin(account, .ciallo)
                }
                .disabled(busy && !live.running).opacity(busy && !live.running ? 0.35 : 1)
                LeadButton(title: live.fingerprinting ? "停止" : "指纹", quiet: true) {
                    live.fingerprinting ? runner.stop() : runner.begin(account, .fingerprint)
                }
                .disabled((busy && !live.fingerprinting) || !checks.hasFingerprintEnv)
                .opacity((busy && !live.fingerprinting) || !checks.hasFingerprintEnv ? 0.35 : 1)
            }
        }
        .padding(.horizontal, 2)
    }

    /// 12/3 从服务器移除 · 检测记录留在本机
    private func goneTag(_ account: SiteAccount) -> String {
        if let since = account.removed ?? nil { return "\(SiteText.day(since)) 从服务器移除 · 检测记录留在本机" }
        return "已从服务器移除 · 检测记录留在本机"
    }

    // MARK: Facts

    private func facts(_ account: SiteAccount, _ server: ServerAccount) -> some View {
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
                    Text(row.0).font(.site(11.5)).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
                    if row.1.count == 1 {
                        Text(row.1[0]).font(.site(12)).monospacedDigit().foregroundStyle(row.2 ?? Color.primary)
                            .lineLimit(2).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 0) {
                            ForEach(Array(row.1.enumerated()), id: \.offset) { column, cell in
                                Text(cell).frame(width: column < row.1.count - 1 ? 84 : nil, alignment: .leading)
                            }
                            Spacer(minLength: 0)
                        }
                        .font(.site(12)).monospacedDigit().lineLimit(1)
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

    // MARK: Ciallo

    @ViewBuilder private func ciallo(_ account: SiteAccount, _ live: CheckLive) -> some View {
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
                quiet("没有 Ciallo 记录")
            } else if !account.checkable && records.isEmpty {
                quiet("Ciallo 检测只支持 OpenAI 账号")
            } else if records.isEmpty && !live.running {
                quiet("还没有检测过")
            } else {
                SiteSheet {
                    CheckReply(account: account).padding(14)
                    ForEach(records.prefix(allCiallo ? 100 : 5)) { record in
                        Hairline()
                        HistoryLine(record: record)
                    }
                    if records.count > 5 {
                        Hairline()
                        more(allCiallo ? "收起" : "显示全部 \(min(records.count, 100)) 条") { allCiallo.toggle() }
                    }
                }
            }
        }
    }

    // MARK: 指纹

    @ViewBuilder private func fingerprint(_ account: SiteAccount, _ live: CheckLive) -> some View {
        let records = Array(checks.fingerprints.filter { $0.account == account.name }.reversed())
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
                        Text(checks.fingerprintStatus ?? "三轮采样中…").font(.site(12)).foregroundStyle(.secondary)
                        FingerprintProgress(live: live)
                    }
                    .padding(14)
                }
            } else if let error = live.fingerprintError {
                SiteSheet {
                    Text("失败：\(error)").font(.site(12)).foregroundStyle(Palette.warn)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                }
            } else if !records.isEmpty {
                SiteSheet {
                    ForEach(Array(records.prefix(allFingerprints ? 30 : 5).enumerated()), id: \.element.id) { index, record in
                        if index > 0 { Hairline() }
                        fingerprintLine(record)
                    }
                    if records.count > 5 {
                        Hairline()
                        more(allFingerprints ? "收起" : "显示全部 \(min(records.count, 30)) 条") { allFingerprints.toggle() }
                    }
                }
            } else {
                quiet(account.gone ? "没有指纹记录" : !account.checkable ? "指纹检测只支持 OpenAI 账号"
                      : checks.hasFingerprintEnv ? "还没有检测过" : "还没有安装指纹检测环境")
            }
        }
    }

    /// A past fingerprint: tap it for the models it was compared with.
    @ViewBuilder private func fingerprintLine(_ record: FingerprintRecord) -> some View {
        let open = openFingerprint == record.id
        Button {
            withAnimation(.snappy(duration: 0.2)) { openFingerprint = open ? nil : record.id }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "chevron.right").font(.system(size: 8 * zoom, weight: .bold)).foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                Text(HistoryLine.time(record.date, record.time)).foregroundStyle(.secondary).frame(width: HistoryLine.timeWidth, alignment: .leading)
                if let error = record.error {
                    Text("失败：\(error)").foregroundStyle(Palette.warn).lineLimit(1)
                } else {
                    Text([record.prediction, record.probability.map(SiteText.percent)].compactMap { $0 }.joined(separator: " "))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let match = record.match {
                    Text(match ? "一致" : "不一致").fontWeight(.semibold).foregroundStyle(match ? Color.primary : Palette.alarm).fixedSize()
                }
            }
            .font(.site(11.5)).monospacedDigit()
            .padding(.horizontal, 14).padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if open {
            FingerprintResult(record: record).padding(.leading, 34).padding(.trailing, 14).padding(.bottom, 14).padding(.top, 2)
        }
    }

    /// The last row of a list cut short: show the rest, or fold it again.
    private func more(_ title: String, _ action: @escaping () -> Void) -> some View {
        HStack {
            SiteLink(title: title, action: action)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
    }

    private func quiet(_ text: String) -> some View {
        SiteSheet {
            Text(text).font(.site(12)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 12)
        }
    }
}

/// One of an account's two windows, large: how much is left as a number and 20 cells, when it resets, what it has
/// cost so far. Half the phone's width, so the reset's moment and the cost each take their own line.
private struct WindowCard: View {
    let title: String
    let window: ServerWindow?

    var body: some View {
        let used = window.map { max(0, min(100, $0.utilization)) }
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.site(11)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(used.map { "\(Int((100 - $0).rounded()))" } ?? "—").font(.site(26, .semibold)).tracking(-0.5)
                    .foregroundStyle(used == nil ? Color.secondary : QuotaLine.tint(used))
                if used != nil { Text("% 剩余").font(.site(12, .medium)).foregroundStyle(.secondary) }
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
                Text(SiteText.reset(window)).font(.site(11.5)).padding(.top, 12)
                VStack(alignment: .leading, spacing: 2) {
                    if let reset = window.resetsAt, reset > Date() { Text(Self.moment(reset)) }
                    Text((["已用 \(Fmt.usd(window.cost))", window.requests > 0 ? "\(window.requests.formatted()) 次" : nil] as [String?])
                        .compactMap { $0 }.joined(separator: " · "))
                    if window.tokens > 0 { Text(TokenFmt.count(Double(window.tokens)) + " tokens") }
                }
                .font(.site(11)).foregroundStyle(.secondary).padding(.top, 3)
            } else {
                Text("服务器没有给出这个窗口").font(.site(11.5)).foregroundStyle(.secondary).padding(.top, 12)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
            }
        }
        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.85)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.back))
    }

    /// 今天 15:21, 明天 03:10, 12/14 12:32
    static func moment(_ date: Date) -> String {
        let time = date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        if Calendar.current.isDateInToday(date) { return "今天 \(time)" }
        if Calendar.current.isDateInTomorrow(date) { return "明天 \(time)" }
        return "\(SiteText.day(date)) \(time)"
    }
}

/// One past Ciallo check. Long-press it for the whole reply and to change its mark.
private struct HistoryLine: View {
    let record: CheckRecord

    static let timeWidth: CGFloat = 76 * zoom
    static func time(_ date: Date?, _ fallback: String) -> String {
        date.map { $0.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) } ?? fallback
    }

    var body: some View {
        let text = (record.ok ? record.reply : record.error) ?? ""
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(Self.time(record.date, record.time)).foregroundStyle(.secondary).frame(width: Self.timeWidth, alignment: .leading)
            Text(text.replacingOccurrences(of: "\n", with: " "))
                .foregroundStyle(record.ok ? Color.primary : Palette.warn).lineLimit(1).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
            Text(record.first_token.map { String(format: "%.1fs", $0) } ?? "").foregroundStyle(.secondary).fixedSize()
            verdict.fontWeight(.semibold).fixedSize()
        }
        .font(.site(11.5)).monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 9)
        .background(Palette.back)
        .contentShape(.contextMenuPreview, Rectangle())
        .contextMenu {
            if record.ok {
                Button("标为正常") { CheckStore.shared.mark(record, "正常") }
                Button("标为异常") { CheckStore.shared.mark(record, "异常") }
                Button("清除标记") { CheckStore.shared.mark(record, nil) }.disabled(record.mark == nil)
            }
            Button("拷贝回答") { UIPasteboard.general.string = text }.disabled(text.isEmpty)
        } preview: {
            VStack(alignment: .leading, spacing: 8) {
                Text([Self.time(record.date, record.time), record.first_token.map { String(format: "首字 %.1fs", $0) },
                      record.total.map { String(format: "共 %.1fs", $0) }].compactMap { $0 }.joined(separator: " · "))
                    .font(.site(11)).monospacedDigit().foregroundStyle(.secondary)
                Text(text.ifEmpty("没有回答")).font(.site(12.5)).lineSpacing(2.5)
                    .foregroundStyle(record.ok ? Color.primary : Palette.warn)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
            .frame(width: 320, alignment: .leading)
            .background(Palette.window)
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

/// A fingerprint opened: the model it most looks like, how sure, and the runners-up.
private struct FingerprintResult: View {
    let record: FingerprintRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let error = record.error {
                Text("失败：\(error)").font(.site(12)).foregroundStyle(Palette.warn).fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(record.prediction ?? "—").font(.site(15, .semibold)).lineLimit(1)
                        if let p = record.probability { Text(SiteText.percent(p)).font(.site(12)).foregroundStyle(.secondary) }
                        Spacer(minLength: 4)
                        Text(record.date.map(SiteText.ago) ?? "").font(.site(11)).foregroundStyle(.secondary)
                    }
                    if let match = record.match {
                        Text(match ? "和请求的模型一致" : "和请求的 \(record.model ?? "模型") 不一致")
                            .font(.site(11.5, .medium)).foregroundStyle(match ? Color.secondary : Palette.alarm)
                    }
                }
                ForEach(Array((record.candidates ?? []).prefix(5).enumerated()), id: \.offset) { _, candidate in
                    HStack(spacing: 10) {
                        Text(candidate.name).font(.site(11.5)).lineLimit(1).truncationMode(.middle).frame(width: 128 * zoom, alignment: .leading)
                        Share(fraction: (candidate.probability ?? 0) <= 1 ? candidate.probability ?? 0 : (candidate.probability ?? 0) / 100)
                        Text(SiteText.percent(candidate.probability ?? 0)).font(.site(11)).foregroundStyle(.secondary)
                            .frame(width: 36 * zoom, alignment: .trailing)
                    }
                }
                if let warning = record.warning, !warning.isEmpty {
                    Text(warning).font(.site(11)).foregroundStyle(Palette.warn).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .monospacedDigit()
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
