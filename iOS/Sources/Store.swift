import Foundation
import Observation

struct QuotaWindow: Hashable {
    var pct: Double
    var reset: Date?
}

struct Account: Identifiable, Hashable {
    var id: Int
    var name: String
    var platform: String
    var status: String
    var schedulable: Bool
    var error: String
    var email: String?
    var plan: String?
    var subscriptionExpires: Date?
    var expiresAt: Date?
    var rateLimitReset: Date?
    var lastUsed: Date?
    var fiveHour: QuotaWindow?
    var sevenDay: QuotaWindow?
    var todayRequests: Int?
    var todayTokens: Int?
    var todayCost: Double?

    /// Text in the first pair of brackets of the name ("GPT(日区)-x@y" → "日区"), else the name.
    var label: String {
        for (open, close) in [("(", ")"), ("（", "）")] {
            if let a = name.range(of: open), let b = name.range(of: close, range: a.upperBound..<name.endIndex), a.upperBound < b.lowerBound {
                return String(name[a.upperBound..<b.lowerBound])
            }
        }
        return name
    }

    /// What a row is called: the label, an address without its domain.
    var title: String {
        guard label.contains("@") else { return label }
        return String(label.split(separator: "@").first ?? Substring(label))
    }

    enum State: Equatable { case fine, limited(Date), paused, off, failed }
    var state: State {
        if status == "error" { return .failed }
        if status != "active" { return .off }
        if let reset = rateLimitReset, reset > Date() { return .limited(reset) }
        return schedulable ? .fine : .paused
    }

    var planName: String? {
        guard let plan, !plan.isEmpty else { return nil }
        return ["plus": "Plus", "pro": "Pro", "team": "Team", "free": "Free", "enterprise": "Enterprise"][plan.lowercased()] ?? plan.capitalized
    }

    var expires: Date? { subscriptionExpires ?? expiresAt }
}

struct UserRank: Identifiable, Hashable {
    var id: Int
    var name: String
    var cost: Double
    var requests: Int
    var tokens: Int
}

struct RequestRow: Identifiable, Hashable {
    var id: Int
    var at: Date
    var user: String
    var accountID: Int
    var model: String
    var input: Int
    var output: Int
    var cost: Double
}

/// One reading of an account's windows by the server's recorder.
struct Reading: Hashable {
    var time: Date
    var fiveHour: Double?
    var sevenDay: Double?
}

@Observable @MainActor
final class Store {
    static let shared = Store()

    private static let accessKey = "access", refreshKey = "refresh"

    private(set) var signedIn = Keychain.get("access") != nil
    private(set) var email: String?

    private(set) var accounts: [Account] = []
    private(set) var history: [Int: [Reading]] = [:]
    private(set) var recorderPolled: Date?
    private(set) var recorderFailures = 0
    private(set) var ranking: [UserRank] = []
    private(set) var recent: [RequestRow] = []
    private(set) var loading = false
    private(set) var loadedAt: Date?
    /// Why what is shown may be out of date.
    var note: String?

    var rankDays = 1 { didSet { if rankDays != oldValue { Task { await loadUsers() } } } }

    private init() {
        #if targetEnvironment(simulator)
        // For trying the pages in the simulator: an access token handed in at launch (no refresh token).
        if let token = ProcessInfo.processInfo.environment["SWAPDECK_ACCESS"], !token.isEmpty {
            Keychain.set(Self.accessKey, token)
            Keychain.set(Self.refreshKey, nil)
            signedIn = true
        }
        #endif
    }

    // MARK: Session

    enum SignInStep { case done, needsCode(String), failed(String) }

    func signIn(account: String, password: String) async -> SignInStep {
        switch await API.login(email: API.account(account), password: password) {
        case .success(.tokens(let tokens)): return await adopt(tokens)
        case .success(.needsCode(let temp)): return .needsCode(temp)
        case .failure(let failure): return .failed(failure.message)
        }
    }

    func signIn(tempToken: String, code: String) async -> SignInStep {
        switch await API.login2FA(tempToken: tempToken, code: code.trimmingCharacters(in: .whitespaces)) {
        case .success(let tokens): return await adopt(tokens)
        case .failure(let failure): return .failed(failure.message)
        }
    }

    private func adopt(_ tokens: API.Tokens) async -> SignInStep {
        guard case .success(let me) = await API.call("user/profile", token: tokens.access) else { return .failed("读不到这个账号的资料") }
        guard me["role"] as? String == "admin" else { return .failed("这个账号不是站点管理员。") }
        Keychain.set(Self.accessKey, tokens.access)
        Keychain.set(Self.refreshKey, tokens.refresh)
        email = me["email"] as? String
        signedIn = true
        await refresh()
        return .done
    }

    func signOut() {
        Keychain.set(Self.accessKey, nil)
        Keychain.set(Self.refreshKey, nil)
        signedIn = false
        email = nil; accounts = []; history = [:]; ranking = []; recent = []; recorderPolled = nil; note = nil; loadedAt = nil
    }

    /// The access token, renewed first when `renew`; nil when it cannot be.
    private func token(renew: Bool) async -> String? {
        if !renew { return Keychain.get(Self.accessKey) }
        guard let refresh = Keychain.get(Self.refreshKey), case .success(let renewed) = await API.refresh(refresh) else { return nil }
        Keychain.set(Self.accessKey, renewed.access)
        Keychain.set(Self.refreshKey, renewed.refresh ?? refresh)
        return renewed.access
    }

    /// An admin call; an expired access token is renewed once, and signing in again is asked for when it cannot be.
    func api(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil) async -> Result<[String: Any], API.Failure> {
        for renew in [false, true] {
            guard let token = await token(renew: renew) else { break }
            let result = await API.call(path, method: method, query: query, body: body, token: token)
            guard case .failure(let failure) = result, failure.status == 401 else { return result }
        }
        expired()
        return .failure(API.Failure(status: 401, message: "登录已失效，请重新登录。"))
    }

    private func swapdeck(_ path: String, query: [URLQueryItem]? = nil, body: Any? = nil) async -> Result<Data, API.Failure> {
        for renew in [false, true] {
            guard let token = await token(renew: renew) else { break }
            let result = await API.swapdeck(path, query: query, body: body, token: token)
            guard case .failure(let failure) = result, failure.status == 401 else { return result }
        }
        return .failure(API.Failure(status: 401, message: "登录已失效"))
    }

    private func expired() {
        guard signedIn else { return }
        signOut()
        note = "登录已失效，请重新登录。"
    }

    // MARK: Reading

    func refresh() async {
        guard signedIn, !loading else { return }
        loading = true
        defer { loading = false; loadedAt = Date() }
        if email == nil, case .success(let me) = await api("user/profile") { email = me["email"] as? String }
        async let a: Void = loadAccounts()
        async let b: Void = loadUsers()
        async let c: Void = loadHistory()
        _ = await (a, b, c)
    }

    private func loadAccounts() async {
        var rows: [[String: Any]] = []
        for page in 1...10 {
            let query = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page_size", value: "100")]
            switch await api("admin/accounts", query: query) {
            case .success(let data):
                let items = API.list(data)
                rows += items
                if items.count == 100 { continue }
            case .failure(let failure):
                if failure.status != 401 { note = "读取账号失败：\(failure.message)" }
                return
            }
            break
        }
        var list = rows.compactMap(Self.account)
        let ids = list.map(\.id)
        async let usage = api("admin/accounts/usage/batch", body: ["account_ids": ids])
        async let today = api("admin/accounts/today-stats/batch", body: ["account_ids": ids])
        let usageMap = (try? await usage.get())?["usage"] as? [String: Any] ?? [:]
        let todayMap = (try? await today.get())?["stats"] as? [String: Any] ?? [:]
        for i in list.indices {
            let key = String(list[i].id)
            if let info = usageMap[key] as? [String: Any] {
                list[i].fiveHour = Self.window(info["five_hour"])
                list[i].sevenDay = Self.window(info["seven_day"])
            }
            if let stats = todayMap[key] as? [String: Any] {
                list[i].todayRequests = API.int(stats["requests"])
                list[i].todayTokens = API.int(stats["tokens"])
                list[i].todayCost = API.number(stats["cost"])
            }
        }
        accounts = list
        note = nil
    }

    /// The recorder's readings of the last 7 days, for each account's chart, and how the recorder is doing.
    private func loadHistory() async {
        let since = API.iso(Date().addingTimeInterval(-7 * 86400))
        guard case .success(let data) = await swapdeck("history", query: [URLQueryItem(name: "since", value: since)]),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        recorderPolled = API.date(object["polledAt"])
        recorderFailures = API.int(object["failures"]) ?? 0
        var out: [Int: [Reading]] = [:]
        for row in object["records"] as? [[String: Any]] ?? [] {
            guard let id = API.int(row["id"]), let time = API.date(row["time"]) else { continue }
            let five = (row["fiveHour"] as? [String: Any]).flatMap { API.number($0["pct"]) }
            let seven = (row["sevenDay"] as? [String: Any]).flatMap { API.number($0["pct"]) }
            out[id, default: []].append(Reading(time: time, fiveHour: five, sevenDay: seven))
        }
        for id in out.keys { out[id]?.sort { $0.time < $1.time } }
        history = out
    }

    func loadUsers() async {
        guard signedIn else { return }
        let days = rankDays
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"; day.locale = Locale(identifier: "en_US_POSIX")
        let end = Date(), start = Calendar.current.date(byAdding: .day, value: -(days - 1), to: end) ?? end
        let zone = TimeZone.current.identifier
        async let rank = api("admin/dashboard/users-ranking", query: [
            URLQueryItem(name: "start_date", value: day.string(from: start)), URLQueryItem(name: "end_date", value: day.string(from: end)),
            URLQueryItem(name: "timezone", value: zone), URLQueryItem(name: "limit", value: "200")])
        async let logs = api("admin/usage", query: [URLQueryItem(name: "page", value: "1"), URLQueryItem(name: "page_size", value: "60"),
                                                    URLQueryItem(name: "timezone", value: zone)])
        if case .success(let data) = await rank, days == rankDays {
            ranking = (data["ranking"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = API.int(row["user_id"]) else { return nil }
                let username = (row["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let email = API.shortName(row["email"] as? String ?? "#\(id)")
                return UserRank(id: id, name: username ?? String(email.split(separator: "@").first ?? Substring(email)),
                                cost: API.number(row["actual_cost"]) ?? 0, requests: API.int(row["requests"]) ?? 0, tokens: API.int(row["tokens"]) ?? 0)
            }
            .filter { $0.requests > 0 || $0.cost > 0 }
            .sorted { ($0.cost, $0.requests) > ($1.cost, $1.requests) }
        }
        if case .success(let data) = await logs {
            recent = API.list(data).compactMap { row in
                guard let id = API.int(row["id"]), let at = API.date(row["created_at"]) else { return nil }
                let user = row["user"] as? [String: Any]
                let name = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? API.shortName(user?["email"] as? String ?? "#\(API.int(row["user_id"]) ?? 0)")
                return RequestRow(id: id, at: at, user: name, accountID: API.int(row["account_id"]) ?? 0, model: row["model"] as? String ?? "—",
                                  input: API.int(row["input_tokens"]) ?? 0, output: API.int(row["output_tokens"]) ?? 0,
                                  cost: API.number(row["actual_cost"]) ?? API.number(row["total_cost"]) ?? 0)
            }
        }
    }

    func account(_ id: Int) -> Account? { accounts.first { $0.id == id } }

    // MARK: Writing

    /// Pauses or resumes scheduling: a paused account keeps its quota but gets no new requests.
    func setSchedulable(_ id: Int, _ on: Bool) async -> String? {
        if case .failure(let failure) = await api("admin/accounts/\(id)/schedulable", body: ["schedulable": on]) {
            return (on ? "恢复调度失败：" : "暂停调度失败：") + failure.message
        }
        if let i = accounts.firstIndex(where: { $0.id == id }) { accounts[i].schedulable = on }
        return nil
    }

    func clearError(_ id: Int) async -> String? {
        if case .failure(let failure) = await api("admin/accounts/\(id)/clear-error", body: [String: Any]()) { return "清除错误失败：\(failure.message)" }
        await refresh()
        return nil
    }

    func clearRateLimit(_ id: Int) async -> String? {
        if case .failure(let failure) = await api("admin/accounts/\(id)/clear-rate-limit", body: [String: Any]()) { return "解除限流失败：\(failure.message)" }
        await refresh()
        return nil
    }

    /// Deletes the account from the server with the group and key opened to check it, and its check key from the
    /// check service, as the Mac app does. Returns what went wrong, or nil.
    func delete(_ account: Account) async -> String? {
        if case .failure(let failure) = await api("admin/accounts/\(account.id)", method: "DELETE") { return "删除账号失败：\(failure.message)" }
        accounts.removeAll { $0.id == account.id }
        let name = API.checkPrefix + String(account.id)
        for page in 1...10 {
            guard case .success(let data) = await api("keys", query: [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page_size", value: "100")]) else { break }
            let items = API.list(data)
            for item in items where item["name"] as? String == name {
                if let id = API.int(item["id"]) { _ = await api("keys/\(id)", method: "DELETE") }
            }
            if items.count < 100 { break }
        }
        if case .success(let data) = await api("admin/groups/all"),
           let id = API.list(data).first(where: { $0["name"] as? String == name }).flatMap({ API.int($0["id"]) }) {
            _ = await api("admin/groups/\(id)", method: "DELETE")
        }
        var problem: String?
        if case .success(let data) = await swapdeck("checks/script", body: ["args": ["--accounts-json"]]),
           let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let out = (reply["out"] as? String)?.data(using: .utf8),
           let file = try? JSONSerialization.jsonObject(with: out) as? [String: Any],
           let entries = file["accounts"] as? [[String: Any]],
           entries.contains(where: { $0["name"] as? String == account.name }) {
            let kept = entries.filter { $0["name"] as? String != account.name }
            if let input = try? JSONSerialization.data(withJSONObject: kept) {
                let saved = await swapdeck("checks/script", body: ["args": ["--save-accounts"], "input": String(decoding: input, as: UTF8.self)])
                if case .failure(let failure) = saved { problem = "账号已删除，但检测 Key 没去掉：\(failure.message)" }
            }
        }
        await refresh()
        return problem
    }

    // MARK: Parsing

    private static func account(_ row: [String: Any]) -> Account? {
        guard let id = API.int(row["id"]) else { return nil }
        let credentials = row["credentials"] as? [String: Any] ?? [:]
        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return Account(
            id: id, name: row["name"] as? String ?? "#\(id)", platform: row["platform"] as? String ?? "",
            status: row["status"] as? String ?? "", schedulable: row["schedulable"] as? Bool ?? true, error: row["error_message"] as? String ?? "",
            email: text(credentials["email"]) ?? text(row["parent_email"]),
            plan: text(credentials["plan_type"]) ?? text(row["parent_plan_type"]),
            subscriptionExpires: API.date(credentials["subscription_expires_at"]) ?? API.date(row["parent_subscription_expires_at"]),
            expiresAt: API.date(row["expires_at"]), rateLimitReset: API.date(row["rate_limit_reset_at"]), lastUsed: API.date(row["last_used_at"]))
    }

    private static func window(_ value: Any?) -> QuotaWindow? {
        guard let w = value as? [String: Any] else { return nil }
        return QuotaWindow(pct: API.number(w["utilization"]) ?? 0, reset: API.date(w["resets_at"]))
    }
}
