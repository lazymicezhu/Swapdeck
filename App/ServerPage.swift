import SwiftUI

/// The 服务器 tab of the Ciallo window: the relay's load, every upstream account with its quota windows, reset
/// times and subscription end, who has been using it — and a Ciallo or fingerprint check of any one account.
struct ServerPage: View {
    @EnvironmentObject var store: AppStore
    @State private var admin = AdminStore.shared
    @State private var confirmCleanup = false
    @State private var cleaning = false

    var body: some View {
        Group {
            if admin.signedIn {
                dashboard
            } else if admin.checking {
                ProgressView("正在连接服务器…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                AdminLoginView()
            }
        }
        .task {
            if !admin.signedIn { await admin.detect() }
            while !Task.isCancelled {
                // A closed window keeps its view; it should not keep asking the server.
                if CialloWindow.shared.isVisible { await admin.refresh() }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private var dashboard: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let message = admin.message {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(message).font(.callout).textSelection(.enabled).lineLimit(2)
                    Spacer()
                    Button("知道了") { admin.message = nil }.controlSize(.small)
                }
                .padding(.horizontal, 18).padding(.vertical, 7)
                .background(Color.orange.opacity(0.1))
            }
            loadStrip
            Divider()
            HStack(spacing: 0) {
                accountsPane
                Divider()
                usersPane.frame(width: 318)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Text("服务器").font(.headline)
            Text(Sub2API.site.host ?? "").font(.caption).foregroundStyle(.secondary)
            if let email = admin.email { Text(email).font(.caption).foregroundStyle(.secondary) }
            Spacer()
            if admin.refreshing {
                ProgressView().controlSize(.small)
            } else if let at = admin.refreshedAt {
                Text("更新于 \(formatDate(at, "HH:mm:ss"))").font(.caption).foregroundStyle(.secondary)
            }
            Button("刷新") { Task { await admin.refresh() } }.disabled(admin.refreshing)
            Button(cleaning ? "清理中…" : "清理检测 Key") { confirmCleanup = true }
                .disabled(cleaning || store.anyRunning)
                .help("删除本应用在服务器上为检测开通的 \(AdminStore.prefix)* 分组和 Key")
            Button("退出登录") { admin.signOut() }
        }
        .controlSize(.small)
        .padding(.horizontal, 18).padding(.vertical, 10)
        .confirmationDialog("清理检测用的分组和 Key？", isPresented: $confirmCleanup) {
            Button("清理", role: .destructive) {
                cleaning = true
                Task { await store.removeCheckKeys(); cleaning = false }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("会删除服务器上所有名字以 \(AdminStore.prefix) 开头的分组和你名下同名的 Key，并把这些 Key 从本地账号列表里去掉。检测历史和标记不受影响；下次检测会重新开通。")
        }
    }

    // MARK: Load

    private var loadStrip: some View {
        let o = admin.overview
        let inUse = admin.accounts.compactMap(\.inUse).reduce(0, +), capacity = admin.accounts.compactMap(\.capacity).reduce(0, +)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                tile("健康分", o?.healthScore.map(String.init) ?? "—", tint: o?.healthScore.map { $0 >= 90 ? .green : $0 >= 70 ? .orange : .red })
                tile("CPU", percent(o?.cpu), tint: level(o?.cpu))
                tile("内存", percent(o?.memoryPercent), sub: o?.memoryUsedMB.flatMap { used in o?.memoryTotalMB.map { "\(gb(used)) / \(gb($0)) GB" } }, tint: level(o?.memoryPercent))
                tile("QPS", o?.qps.map { String(format: "%.1f", $0) } ?? "—", sub: o?.qpsPeak.map { String(format: "峰值 %.1f", $0) })
                tile("并发", capacity > 0 ? "\(inUse) / \(capacity)" : "—", sub: o?.queueDepth.map { "排队 \($0)" })
                tile("错误率", o?.errorRate.map { String(format: "%.2f%%", $0 <= 1 ? $0 * 100 : $0) } ?? "—",
                     tint: o?.errorRate.map { ($0 <= 1 ? $0 * 100 : $0) < 1 ? .green : ($0 <= 1 ? $0 * 100 : $0) < 5 ? .orange : .red })
                tile("首字 P50", o?.ttftP50.map { String(format: "%.1fs", Double($0) / 1000) } ?? "—")
                tile("近 1 小时", o?.requests.map { "\($0.formatted()) 次" } ?? "—", sub: o?.tokens.map { "\(compactNumText($0)) tokens" })
                tile("依赖", o == nil ? "—" : (o?.dbOK == false || o?.redisOK == false ? "异常" : "正常"),
                     sub: o.map { "DB \($0.dbOK == false ? "✗" : "✓")  Redis \($0.redisOK == false ? "✗" : "✓")" },
                     tint: o.map { $0.dbOK == false || $0.redisOK == false ? .red : .green })
            }
            if let note = admin.overviewNote { Text(note).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(.horizontal, 18).padding(.vertical, 10)
    }

    private func tile(_ title: String, _ value: String, sub: String? = nil, tint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(size: 15, weight: .semibold, design: .rounded)).foregroundStyle(tint ?? .primary).lineLimit(1).minimumScaleFactor(0.7)
            Text(sub ?? " ").font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9).padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }

    private func percent(_ v: Double?) -> String { v.map { String(format: "%.0f%%", $0) } ?? "—" }
    private func level(_ v: Double?) -> Color? { v.map { $0 < 70 ? .green : $0 < 90 ? .orange : .red } }
    private func gb(_ mb: Int) -> String { String(format: "%.1f", Double(mb) / 1024) }

    // MARK: Accounts

    private var accountsPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text("账号").frame(maxWidth: .infinity, alignment: .leading)
                Text("今日").frame(width: 74, alignment: .trailing)
                Text("5 小时").frame(width: 108, alignment: .leading)
                Text("7 天").frame(width: 108, alignment: .leading)
                Text("订阅到期").frame(width: 82, alignment: .leading)
                Text("检测").frame(width: 112, alignment: .center)
            }
            .font(.caption).foregroundStyle(.secondary)
            .padding(.horizontal, 18).padding(.vertical, 6)
            Divider()
            if admin.accounts.isEmpty {
                Text(admin.refreshing ? "读取中…" : "没有账号").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(admin.accounts) { account in
                            accountRow(account)
                            Divider().padding(.leading, 18)
                        }
                    }
                }
            }
        }
    }

    private func accountRow(_ a: ServerAccount) -> some View {
        let state = Self.state(a)
        let busy = store.preparing.contains(a.id)
        let card = store.cards.first { $0.name == a.name }
        let checkable = a.platform == "openai"
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Circle().fill(state.color).frame(width: 7, height: 7)
                    Text(a.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if let plan = a.planType {
                        Text(plan).font(.caption2).padding(.horizontal, 4).padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                }
                Text([state.text, a.capacity.map { "并发 \(a.inUse ?? 0)/\($0)" }, a.lastUsed.map { "最近 \(relativeTimeText($0))" }]
                    .compactMap { $0 }.joined(separator: " · "))
                    .font(.caption2).foregroundStyle(state.bad ? state.color : .secondary).lineLimit(1)
                    .help(a.error.isEmpty ? state.text : a.error)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text(a.todayCost.map { String(format: "$%.2f", $0) } ?? "—").font(.callout.monospacedDigit())
                Text(a.todayRequests.map { "\($0.formatted()) 次" } ?? " ").font(.caption2).foregroundStyle(.secondary)
            }
            .frame(width: 74, alignment: .trailing)

            windowCell(a.fiveHour).frame(width: 108, alignment: .leading)
            windowCell(a.sevenDay).frame(width: 108, alignment: .leading)

            VStack(alignment: .leading, spacing: 2) {
                let end = a.subscriptionExpires ?? a.expiresAt
                Text(end.map { formatDate($0, "yyyy-MM-dd") } ?? "—").font(.caption.monospacedDigit())
                Text(end.map(Self.remaining) ?? " ").font(.caption2)
                    .foregroundStyle(end.map { $0.timeIntervalSinceNow < 3 * 86400 ? Color.red : $0.timeIntervalSinceNow < 7 * 86400 ? .orange : .secondary } ?? .secondary)
            }
            .frame(width: 82, alignment: .leading)
            .help(Self.expiryHelp(a))

            HStack(spacing: 4) {
                if busy {
                    ProgressView().controlSize(.small)
                    Text("开通中").font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Ciallo") { Task { await store.check(a, kind: .ciallo) } }
                        .disabled(!checkable || card?.phase.running == true)
                    Button("指纹") { Task { await store.check(a, kind: .fingerprint) } }
                        .disabled(!checkable || card?.fpRunning == true)
                }
            }
            .controlSize(.small)
            .frame(width: 112)
            .help(checkable ? (card == nil ? "第一次会先在服务器上开通只含这个账号的分组和 Key" : "用已有的 Key 检测") : "只支持 OpenAI 账号")
        }
        .padding(.horizontal, 18).padding(.vertical, 7)
    }

    private func windowCell(_ window: ServerWindow?) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if let w = window {
                let used = min(max(w.utilization, 0), 100)
                let color: Color = used < 70 ? .green : used < 90 ? .orange : .red
                HStack(spacing: 5) {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.primary.opacity(0.1))
                            Capsule().fill(color).frame(width: geo.size.width * used / 100)
                        }
                    }
                    .frame(height: 5)
                    Text(String(format: "%.0f%%", w.utilization)).font(.caption.monospacedDigit()).frame(width: 34, alignment: .trailing)
                }
                Text(w.resetsAt.map { $0 > Date() ? "\(Self.remaining($0))刷新" : "已刷新" } ?? "未开始").font(.caption2).foregroundStyle(.secondary)
                    .help(w.resetsAt.map { "刷新时间 \(formatDate($0, "MM-dd HH:mm"))，本窗口 \(w.requests.formatted()) 次 · \(compactNumText(w.tokens)) tokens" } ?? "")
            } else {
                Text("—").font(.caption).foregroundStyle(.secondary)
                Text(" ").font(.caption2)
            }
        }
    }

    private static func state(_ a: ServerAccount) -> (text: String, color: Color, bad: Bool) {
        if a.status == "error" { return ("错误", .red, true) }
        if a.status != "active" { return (a.status == "disabled" || a.status == "inactive" ? "已停用" : a.status, .gray, true) }
        if let reset = a.rateLimitReset, reset > Date() { return ("限流中，\(remaining(reset))恢复", .orange, true) }
        if !a.schedulable { return ("暂停调度", .gray, true) }
        return ("正常", .green, false)
    }

    private static func expiryHelp(_ a: ServerAccount) -> String {
        var lines: [String] = []
        if let d = a.subscriptionExpires { lines.append("订阅到期 \(formatDate(d, "yyyy-MM-dd HH:mm"))") }
        if let d = a.expiresAt { lines.append("账号有效期（sub2api 里设置）\(formatDate(d, "yyyy-MM-dd HH:mm"))") }
        return lines.isEmpty ? "服务器没有这个账号的到期信息" : lines.joined(separator: "\n")
    }

    /// "3天2小时后" / "42分钟后" / "已过期 2 天".
    static func remaining(_ date: Date) -> String {
        let s = Int(date.timeIntervalSinceNow)
        if s < 0 {
            let p = -s
            return p >= 86400 ? "已过期 \(p / 86400) 天" : "已过期"
        }
        if s >= 86400 { return "\(s / 86400)天\((s % 86400) / 3600)小时后" }
        if s >= 3600 { return "\(s / 3600)小时\((s % 3600) / 60)分后" }
        return "\(max(s / 60, 1))分钟后"
    }

    // MARK: Users

    private var usersPane: some View {
        @Bindable var admin = admin
        return VStack(spacing: 0) {
            HStack {
                Text("用户用量").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("", selection: $admin.rankDays) {
                    Text("今日").tag(1)
                    Text("7 天").tag(7)
                    Text("30 天").tag(30)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.mini).frame(width: 150)
            }
            .padding(.horizontal, 14).padding(.vertical, 5)
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    if admin.ranking.isEmpty {
                        Text("这段时间没有用量").font(.caption).foregroundStyle(.secondary).padding(.vertical, 18)
                    } else {
                        HStack {
                            Text("合计 \(admin.rankingRequests.formatted()) 次").font(.caption2).foregroundStyle(.secondary)
                            Spacer()
                            Text(String(format: "$%.2f", admin.rankingCost)).font(.caption.weight(.semibold).monospacedDigit())
                        }
                        .padding(.horizontal, 14).padding(.vertical, 5)
                        let top = max(admin.ranking.map(\.cost).max() ?? 0, 0.0001)
                        ForEach(admin.ranking) { user in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(user.display).font(.callout).lineLimit(1).help(user.email)
                                    Spacer()
                                    Text(String(format: "$%.2f", user.cost)).font(.callout.monospacedDigit())
                                }
                                GeometryReader { geo in
                                    Capsule().fill(Color.accentColor.opacity(0.55)).frame(width: max(geo.size.width * user.cost / top, 2))
                                }
                                .frame(height: 3)
                                Text("\(user.requests.formatted()) 次 · \(compactNumText(user.tokens)) tokens").font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, 14).padding(.vertical, 5)
                        }
                    }
                    Divider().padding(.vertical, 4)
                    HStack {
                        Text("最近请求").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal, 14).padding(.vertical, 4)
                    let names = Dictionary(admin.accounts.map { ($0.id, $0.label) }, uniquingKeysWith: { a, _ in a })
                    ForEach(admin.recent) { r in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(formatDate(r.at, "HH:mm:ss")).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                                Text(r.user).font(.caption.weight(.medium)).lineLimit(1)
                                Spacer()
                                Text(String(format: "$%.3f", r.cost)).font(.caption.monospacedDigit())
                            }
                            Text([r.model, names[r.accountID].map { "→ \($0)" }, "\(compactNumText(r.input + r.cached))↑ \(compactNumText(r.output))↓",
                                  r.durationMs.map { String(format: "%.1fs", Double($0) / 1000) }].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        .padding(.horizontal, 14).padding(.vertical, 3)
                    }
                }
            }
        }
    }
}

/// Signing in as the site's admin; a Codex relay sign-in that is the admin is picked up without this.
private struct AdminLoginView: View {
    @State private var email = ""
    @State private var password = ""
    @State private var code = ""
    @State private var tempToken: String?
    @State private var working = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "server.rack").font(.system(size: 30)).foregroundStyle(.secondary)
            Text("连接服务器").font(.title3.weight(.semibold))
            Text("用 \(Sub2API.site.host ?? "站点") 的管理员账号登录，就能查看服务器负载、各账号用量，并直接检测任意一个账号。")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(width: 380)
            if tempToken == nil {
                TextField("邮箱", text: $email).textContentType(.username)
                SecureField("密码", text: $password).onSubmit(submit)
            } else {
                TextField("两步验证码", text: $code).onSubmit(submit)
            }
            if let error { Text(error).font(.callout).foregroundStyle(.red) }
            Button(working ? "登录中…" : (tempToken == nil ? "登录" : "验证")) { submit() }
                .buttonStyle(.borderedProminent)
                .disabled(working || (tempToken == nil ? email.isEmpty || password.isEmpty : code.isEmpty))
        }
        .textFieldStyle(.roundedBorder)
        .frame(width: 300)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func submit() {
        guard !working else { return }
        working = true
        error = nil
        Task {
            let step = if let tempToken { await AdminStore.shared.signIn(tempToken: tempToken, code: code) }
                       else { await AdminStore.shared.signIn(email: email, password: password) }
            working = false
            switch step {
            case .done: password = ""; code = ""
            case .needsCode(let temp): tempToken = temp
            case .failed(let message): error = message
            }
        }
    }
}
