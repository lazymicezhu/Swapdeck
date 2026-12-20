import Foundation
import Observation

/// The site owner's view of the Lazymice relay (sub2api's /api/v1/admin), the same reads and writes as the Mac
/// app's AdminStore: server load, every upstream account's quota windows and subscription, who used what.
struct ServerWindow: Hashable {
    var utilization: Double
    var resetsAt: Date?
    var requests: Int
    var tokens: Int
    var cost: Double
}

/// Requests, tokens and cost over some days.
struct ServerUsage: Hashable {
    var requests: Int
    var tokens: Int
    var cost: Double
}

struct ServerAccount: Identifiable, Hashable {
    var id: Int
    var name: String
    var platform: String
    var type: String
    var status: String
    var schedulable: Bool
    var error: String
    var email: String?
    var planType: String?
    /// The upstream subscription's end (ChatGPT's entitlement), as sub2api last read it.
    var subscriptionExpires: Date?
    /// The expiry the owner set on the account in sub2api.
    var expiresAt: Date?
    var rateLimitReset: Date?
    var lastUsed: Date?
    var groupIDs: [Int]
    /// Both the 5-hour and the 7-day auto-pause are switched off on the server.
    var autoPauseOff = false
    var fiveHour: ServerWindow?
    var sevenDay: ServerWindow?
    var todayRequests: Int?
    var todayTokens: Int?
    var todayCost: Double?
    /// When it was added to sub2api.
    var createdAt: Date?
    /// What it served in the current subscription month (from its start, or from when it was added if later).
    var cycle: ServerUsage?
    var inUse: Int?
    var capacity: Int?

    /// Text in the first pair of brackets of the name ("GPT(日区)-x@y" → "日区"), the label Ciallo shows.
    var label: String {
        for (open, close) in [("(", ")"), ("（", "）")] {
            if let a = name.range(of: open), let b = name.range(of: close, range: a.upperBound..<name.endIndex), a.upperBound < b.lowerBound {
                return String(name[a.upperBound..<b.lowerBound])
            }
        }
        return name
    }
}

struct ServerOverview: Hashable {
    var healthScore: Int?
    var cpu: Double?
    var memoryUsedMB: Int?
    var memoryTotalMB: Int?
    var memoryPercent: Double?
    var dbOK: Bool?
    var redisOK: Bool?
    var queueDepth: Int?
    var qps: Double?
    var qpsPeak: Double?
    var ttftP50: Int?
    var durationP50: Int?
    var requests: Int?
    var tokens: Int?
}

struct ServerUserRank: Identifiable, Hashable {
    var id: Int
    var email: String
    var username: String
    var cost: Double
    var requests: Int
    var tokens: Int
    var display: String { username.isEmpty ? String(API.shortName(email).split(separator: "@").first ?? "") : username }
}

struct ServerRequest: Identifiable, Hashable {
    var id: Int
    var at: Date
    var user: String
    var accountID: Int
    var model: String
    var input: Int
    var output: Int
    var cached: Int
    var cost: Double
    var durationMs: Int?
}

@Observable @MainActor
final class AdminStore {
    static let shared = AdminStore()
    /// Groups and keys opened for checks carry this prefix, so they can be told apart and cleaned up.
    static let prefix = "ciallo-"
    private static let accessKey = "access", refreshKey = "refresh"

    private(set) var signedIn: Bool
    private(set) var email: String?
    /// Counts sign-ins and sign-outs: a read that comes back under another one than it started in is dropped.
    @ObservationIgnored private(set) var session = 0
    /// The tokens as the keychain has them, read once at launch and written back only when they change.
    @ObservationIgnored private var accessToken: String?
    @ObservationIgnored private var refreshToken: String?
    /// The renewal under way: callers meeting an expired token while it runs wait for it instead of renewing again
    /// (each renewal turns the refresh token over, so only the first of several at once would succeed).
    @ObservationIgnored private var renewal: Task<Renewal, Never>?

    private(set) var accounts: [ServerAccount] = []
    /// The server's accounts were read in full since signing in: only then is an account missing from them gone.
    private(set) var accountsRead = false
    /// The group named ChatGPT, the one the accounts in real use serve; nil until read or when there is none.
    private(set) var chatGPTGroupID: Int?
    private(set) var overview: ServerOverview?
    private(set) var overviewNote: String?
    private(set) var ranking: [ServerUserRank] = []
    private(set) var rankingCost = 0.0
    private(set) var rankingRequests = 0
    /// Why 用户 may be out of date: the last read of the users failed.
    private(set) var usersNote: String?
    private(set) var recent: [ServerRequest] = []
    /// What the whole server cost in each clock hour (the start of the hour) over the last 90 days. 号池's chart.
    private(set) var hourlyCost: [Date: Double] = [:]
    var rankDays = 1 { didSet { if rankDays != oldValue { Task { await loadUsers() } } } }
    private(set) var refreshing = false
    private(set) var refreshedAt: Date?
    /// Why what is shown may be out of date, or what went wrong.
    var message: String?

    private init() {
        accessToken = Keychain.get(Self.accessKey)
        refreshToken = Keychain.get(Self.refreshKey)
        signedIn = accessToken != nil
        #if targetEnvironment(simulator)
        // For trying the pages in the simulator: an access token handed in at launch (no refresh token).
        if let token = ProcessInfo.processInfo.environment["SWAPDECK_ACCESS"], !token.isEmpty {
            keep(access: token, refresh: nil)
            signedIn = true
        }
        #endif
    }

    /// Whether a read begun under `session` may still write what it read.
    func current(_ session: Int) -> Bool { signedIn && self.session == session }

    #if targetEnvironment(simulator)
    /// Made-up data for looking at the pages in the simulator (SWAPDECK_DEMO=1): nothing is read from a server.
    static let demoMode = ProcessInfo.processInfo.environment["SWAPDECK_DEMO"] != nil

    func demo(email: String, accounts: [ServerAccount], group: Int, overview: ServerOverview, ranking: [ServerUserRank],
              recent: [ServerRequest], hourlyCost: [Date: Double]) {
        signedIn = true; session += 1; self.email = email
        self.accounts = accounts; accountsRead = true; chatGPTGroupID = group
        self.overview = overview; self.ranking = ranking
        rankingCost = ranking.reduce(0) { $0 + $1.cost }; rankingRequests = ranking.reduce(0) { $0 + $1.requests }
        self.recent = recent; self.hourlyCost = hourlyCost
        refreshedAt = Date()
    }
    #endif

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
        renewal = nil
        keep(access: tokens.access, refresh: tokens.refresh)
        email = me["email"] as? String
        signedIn = true
        session += 1
        message = nil
        await refresh()
        return .done
    }

    func signOut() {
        renewal = nil
        keep(access: nil, refresh: nil)
        signedIn = false; session += 1; email = nil
        accounts = []; accountsRead = false; chatGPTGroupID = nil; overview = nil; overviewNote = nil
        ranking = []; rankingCost = 0; rankingRequests = 0; usersNote = nil; recent = []; hourlyCost = [:]
        refreshedAt = nil; message = nil
        UsageHistory.shared.clear()
        CheckStore.shared.clear()
    }

    /// Writes the tokens to the keychain, each only when it changed.
    private func keep(access: String?, refresh: String?) {
        if access != accessToken { accessToken = access; Keychain.set(Self.accessKey, access) }
        if refresh != refreshToken { refreshToken = refresh; Keychain.set(Self.refreshKey, refresh) }
    }

    /// The access token as kept; nil when signed out.
    var token: String? { accessToken }

    enum Renewal {
        case renewed(String)
        /// The site turned the refresh token down (or there is none): signing in again is the only way.
        case rejected
        /// It could not be asked (offline, timed out, a server error): the tokens are kept for the next try.
        case failed(API.Failure)
    }

    /// A new access token in place of `stale`, the one a call was just turned away with. Already renewed since
    /// then, the newer one is handed back; one renewal at a time, the others waiting for it. Only the site's
    /// refusal of the refresh token signs out.
    func renew(after stale: String) async -> Renewal {
        if let access = accessToken, access != stale { return .renewed(access) }
        if let renewal { return await renewal.value }
        let session = self.session
        let task = Task { () -> Renewal in
            guard let refresh = self.refreshToken else {
                if self.current(session) { self.expired() }
                return .rejected
            }
            let result = await API.refresh(refresh)
            // Signed out, or in as someone else, meanwhile: nothing of this is kept.
            guard self.current(session) else { return .failed(API.Failure(status: 401, message: "登录已失效")) }
            switch result {
            case .success(let renewed):
                self.keep(access: renewed.access, refresh: renewed.refresh ?? refresh)
                return .renewed(renewed.access)
            case .failure(let failure) where failure.status == 401 || failure.status == 400:
                self.expired()
                return .rejected
            case .failure(let failure):
                return .failed(failure)
            }
        }
        renewal = task
        let result = await task.value
        if renewal == task { renewal = nil }
        return result
    }

    private static let signInAgain = API.Failure(status: 401, message: "登录已失效，请重新登录。")

    /// An admin call; an expired access token is renewed once, and signing in again is asked for when the site
    /// refuses to renew it. A renewal that could not be asked leaves the tokens as they are.
    func api(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil) async -> Result<[String: Any], API.Failure> {
        guard let token = accessToken else { return .failure(Self.signInAgain) }
        let result = await API.call(path, method: method, query: query, body: body, token: token)
        guard case .failure(let failure) = result, failure.status == 401 else { return result }
        switch await renew(after: token) {
        case .renewed(let fresh):
            let again = await API.call(path, method: method, query: query, body: body, token: fresh)
            if case .failure(let failure) = again, failure.status == 401 { expired(); return .failure(Self.signInAgain) }
            return again
        case .rejected: return .failure(Self.signInAgain)
        case .failed(let failure): return .failure(failure)
        }
    }

    /// A call to the recorder or check service beside the relay (`checks/…` for the latter); renewed once like `api`.
    func swapdeck(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil) async -> Result<Data, API.Failure> {
        guard let token = accessToken else { return .failure(Self.signInAgain) }
        let result = await API.swapdeck(path, method: method, query: query, body: body, token: token)
        guard case .failure(let failure) = result, failure.status == 401 else { return result }
        switch await renew(after: token) {
        case .renewed(let fresh): return await API.swapdeck(path, method: method, query: query, body: body, token: fresh)
        case .rejected: return .failure(Self.signInAgain)
        case .failed(let failure): return .failure(failure)
        }
    }

    /// The check service, signed in as this admin.
    func checks(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil) async -> Result<Data, API.Failure> {
        await swapdeck("checks/" + path, method: method, query: query, body: body)
    }

    private func expired() {
        guard signedIn else { return }
        #if targetEnvironment(simulator)
        if Self.demoMode { message = "演示数据：没有连接服务器"; return }
        #endif
        signOut()
        message = "登录已失效，请重新登录。"
    }

    // MARK: Reading

    /// Reads everything again. Asked while a read is under way, it reads once more when that one ends, so what
    /// a check that just finished used is never missed.
    func refresh() async {
        guard signedIn else { return }
        #if targetEnvironment(simulator)
        if Self.demoMode { refreshedAt = Date(); return }
        #endif
        if refreshing { again = true; return }
        refreshing = true
        message = nil
        defer { refreshing = false; refreshedAt = Date() }
        repeat {
            again = false
            let session = self.session
            if email == nil, case .success(let me) = await api("user/profile"), current(session) { email = me["email"] as? String }
            async let a: Void = loadAccounts()
            async let b: Void = loadOverview()
            async let c: Void = loadUsers()
            async let d: Void = loadGroups()
            async let e: Void = loadHourlyCost()
            _ = await (a, b, c, d, e)
            await loadHistory()
        } while again && signedIn
        guard signedIn else { return }
        if !CheckStore.shared.loaded { await CheckStore.shared.load() }
        await CheckStore.shared.follow(accounts)
        RemovedAccounts.shared.update()
    }

    private var again = false

    /// What the server's recorder read since last time.
    private func loadHistory() async {
        let history = UsageHistory.shared, session = self.session
        guard case .success(let data) = await swapdeck("history", query: [URLQueryItem(name: "since", value: API.iso(history.cursor))]),
              current(session) else { return }
        guard let reply = UsageHistory.reply(data) else { return }
        history.merge(reply)
        if reply.failures >= 3 {
            message = "服务器记录器已连续 \(reply.failures) 次没读到额度" + (reply.error.map { "：\($0)" } ?? "")
        }
    }

    /// Finds the ChatGPT group by name, whatever its case. A failed read keeps what was found before.
    private func loadGroups() async {
        let session = self.session
        guard case .success(let data) = await api("admin/groups/all"), current(session) else { return }
        chatGPTGroupID = API.list(data)
            .first { ($0["name"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() == "chatgpt" }
            .flatMap { API.int($0["id"]) }
    }

    private func loadAccounts() async {
        let session = self.session
        var rows: [[String: Any]] = []
        for page in 1...10 {
            let query = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page_size", value: "100")]
            switch await api("admin/accounts", query: query) {
            case .success(let data):
                let items = API.list(data)
                rows += items
                if items.count < 100 { break } else { continue }
            case .failure(let failure):
                if failure.status != 401, current(session) { message = "读取账号失败：\(failure.message)" }
                return
            }
            break
        }
        var list = rows.compactMap(Self.account)
        let ids = list.map(\.id)
        async let usage = api("admin/accounts/usage/batch", body: ["account_ids": ids])
        async let today = api("admin/accounts/today-stats/batch", body: ["account_ids": ids])
        async let busy = api("admin/ops/concurrency")
        let read = list
        async let cycles = loadCycles(read)
        // A batch that could not be read keeps what the last read gave each account, rather than blanking it.
        let usageMap = (try? await usage.get()).map { $0["usage"] as? [String: Any] ?? [:] }
        let todayMap = (try? await today.get()).map { $0["stats"] as? [String: Any] ?? [:] }
        let busyMap = (try? await busy.get()).map { $0["account"] as? [String: Any] ?? [:] }
        let cycleRead = await cycles
        guard current(session) else { return }
        let before = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for i in list.indices {
            let key = String(list[i].id), old = before[list[i].id]
            if let usageMap {
                if let info = usageMap[key] as? [String: Any] {
                    list[i].fiveHour = Self.window(info["five_hour"])
                    list[i].sevenDay = Self.window(info["seven_day"])
                }
            } else {
                list[i].fiveHour = old?.fiveHour; list[i].sevenDay = old?.sevenDay
            }
            if let todayMap {
                if let stats = todayMap[key] as? [String: Any] {
                    list[i].todayRequests = API.int(stats["requests"])
                    list[i].todayTokens = API.int(stats["tokens"])
                    list[i].todayCost = API.number(stats["cost"])
                }
            } else {
                list[i].todayRequests = old?.todayRequests; list[i].todayTokens = old?.todayTokens; list[i].todayCost = old?.todayCost
            }
            if let busyMap {
                if let load = busyMap[key] as? [String: Any] {
                    list[i].inUse = API.int(load["current_in_use"])
                    list[i].capacity = API.int(load["max_capacity"])
                }
            } else {
                list[i].inUse = old?.inUse; list[i].capacity = old?.capacity
            }
            list[i].cycle = cycleRead.failed.contains(list[i].id) ? old?.cycle : cycleRead.found[list[i].id]
        }
        accounts = list
        accountsRead = true
        if message?.hasPrefix("读取账号失败") == true { message = nil }
    }

    private func loadOverview() async {
        let session = self.session
        let result = await api("admin/ops/dashboard/overview")
        guard current(session) else { return }
        switch result {
        case .success(let data):
            let system = data["system_metrics"] as? [String: Any] ?? [:]
            let qps = data["qps"] as? [String: Any] ?? [:]
            overview = ServerOverview(
                healthScore: API.int(data["health_score"]),
                cpu: API.number(system["cpu_usage_percent"]),
                memoryUsedMB: API.int(system["memory_used_mb"]), memoryTotalMB: API.int(system["memory_total_mb"]),
                memoryPercent: API.number(system["memory_usage_percent"]),
                dbOK: system["db_ok"] as? Bool, redisOK: system["redis_ok"] as? Bool,
                queueDepth: API.int(system["concurrency_queue_depth"]),
                qps: API.number(qps["current"]), qpsPeak: API.number(qps["peak"]),
                ttftP50: API.int((data["ttft"] as? [String: Any])?["p50_ms"]),
                durationP50: API.int((data["duration"] as? [String: Any])?["p50_ms"]),
                requests: API.int(data["request_count_total"]), tokens: API.int(data["token_consumed"]))
            overviewNote = nil
        case .failure(let failure):
            overview = nil
            overviewNote = "读不到服务器负载（\(failure.message)）。需要在 sub2api 里开启运维监控。"
        }
    }

    /// The server's cost by clock hour. sub2api names each hour in its database's time zone ("2026-12-07 15:00"),
    /// Asia/Hong_Kong on this server; a failed read keeps what was read before.
    private func loadHourlyCost() async {
        let day = Self.dayFormatter(zone: Self.databaseZone)
        let end = Date(), start = end.addingTimeInterval(-89 * 86400)
        let query = [URLQueryItem(name: "start_date", value: day.string(from: start)), URLQueryItem(name: "end_date", value: day.string(from: end)),
                     URLQueryItem(name: "granularity", value: "hour"), URLQueryItem(name: "timezone", value: Self.databaseZone.identifier)]
        let session = self.session
        guard case .success(let data) = await api("admin/dashboard/trend", query: query), current(session) else { return }
        var out: [Date: Double] = [:]
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = Self.databaseZone
        for row in data["trend"] as? [[String: Any]] ?? [] {
            let n = (row["date"] as? String ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard n.count >= 4, let hour = calendar.date(from: DateComponents(year: n[0], month: n[1], day: n[2], hour: n[3])) else { continue }
            out[hour, default: 0] += API.number(row["cost"]) ?? API.number(row["actual_cost"]) ?? 0
        }
        hourlyCost = out
    }

    static let databaseZone = TimeZone(identifier: "Asia/Hong_Kong") ?? .current

    private static func dayFormatter(zone: TimeZone = .current) -> DateFormatter {
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"; day.locale = Locale(identifier: "en_US_POSIX"); day.timeZone = zone
        return day
    }

    /// The server's users who used anything in the chosen days, with what they used. A read that ends after the
    /// days were switched is dropped.
    func loadUsers() async {
        guard signedIn else { return }
        #if targetEnvironment(simulator)
        if Self.demoMode { return }
        #endif
        let days = rankDays, session = self.session
        let day = Self.dayFormatter()
        let end = Date(), start = Calendar.current.date(byAdding: .day, value: -(days - 1), to: end) ?? end
        let range = [URLQueryItem(name: "start_date", value: day.string(from: start)), URLQueryItem(name: "end_date", value: day.string(from: end)),
                     URLQueryItem(name: "timezone", value: TimeZone.current.identifier)]
        async let rank = api("admin/dashboard/users-ranking", query: range + [URLQueryItem(name: "limit", value: "50")])
        async let logs = api("admin/usage", query: [URLQueryItem(name: "page", value: "1"), URLQueryItem(name: "page_size", value: "40"),
                                                    URLQueryItem(name: "timezone", value: TimeZone.current.identifier)])
        let ranked = await rank
        guard current(session) else { return }
        if days == rankDays {
            switch ranked {
            case .success(let data):
                ranking = (data["ranking"] as? [[String: Any]] ?? []).compactMap { row in
                    guard let id = API.int(row["user_id"]) else { return nil }
                    return ServerUserRank(id: id, email: row["email"] as? String ?? "", username: row["username"] as? String ?? "",
                                          cost: API.number(row["actual_cost"]) ?? 0, requests: API.int(row["requests"]) ?? 0,
                                          tokens: API.int(row["tokens"]) ?? 0)
                }
                .filter { $0.requests > 0 || $0.cost > 0 }
                .sorted { ($0.cost, $0.requests, $1.display) > ($1.cost, $1.requests, $0.display) }
                // The server's totals cover every user, also any past the 50 the ranking returns.
                rankingCost = API.number(data["total_actual_cost"]) ?? ranking.reduce(0) { $0 + $1.cost }
                rankingRequests = API.int(data["total_requests"]) ?? ranking.reduce(0) { $0 + $1.requests }
                usersNote = nil
            case .failure(let failure):
                usersNote = "读取用户失败：\(failure.message)，下面是上次读到的。"
            }
        }
        if case .success(let data) = await logs, current(session) {
            recent = API.list(data).compactMap { row in
                guard let id = API.int(row["id"]), let at = API.date(row["created_at"]) else { return nil }
                let user = row["user"] as? [String: Any]
                let name = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? API.shortName(user?["email"] as? String ?? "#\(API.int(row["user_id"]) ?? 0)")
                return ServerRequest(id: id, at: at, user: name, accountID: API.int(row["account_id"]) ?? 0, model: row["model"] as? String ?? "—",
                                     input: API.int(row["input_tokens"]) ?? 0, output: API.int(row["output_tokens"]) ?? 0,
                                     cached: API.int(row["cache_read_tokens"]) ?? 0,
                                     cost: API.number(row["actual_cost"]) ?? API.number(row["total_cost"]) ?? 0,
                                     durationMs: API.int(row["duration_ms"]))
            }
        }
    }

    // MARK: Parsing

    /// Only the fields shown are taken: the row's `credentials` also holds the account's tokens, which are not kept.
    private static func account(_ row: [String: Any]) -> ServerAccount? {
        guard let id = API.int(row["id"]) else { return nil }
        let credentials = row["credentials"] as? [String: Any] ?? [:]
        let extra = row["extra"] as? [String: Any] ?? [:]
        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return ServerAccount(
            id: id, name: row["name"] as? String ?? "#\(id)", platform: row["platform"] as? String ?? "", type: row["type"] as? String ?? "",
            status: row["status"] as? String ?? "", schedulable: row["schedulable"] as? Bool ?? true, error: row["error_message"] as? String ?? "",
            email: text(credentials["email"]) ?? text(row["parent_email"]),
            planType: text(credentials["plan_type"]) ?? text(row["parent_plan_type"]),
            subscriptionExpires: API.date(credentials["subscription_expires_at"]) ?? API.date(row["parent_subscription_expires_at"]),
            expiresAt: API.date(row["expires_at"]), rateLimitReset: API.date(row["rate_limit_reset_at"]), lastUsed: API.date(row["last_used_at"]),
            groupIDs: (row["group_ids"] as? [Any] ?? []).compactMap(API.int),
            autoPauseOff: extra["auto_pause_5h_disabled"] as? Bool == true && extra["auto_pause_7d_disabled"] as? Bool == true,
            createdAt: API.date(row["created_at"]))
    }

    /// The day the account's current subscription month began: a month before its end, stepped back further for
    /// a longer plan, but never before the account was added. Nil when neither is known.
    static func cycleStart(_ account: ServerAccount, now: Date = Date()) -> Date? {
        guard var start = account.subscriptionExpires else { return account.createdAt }
        let calendar = Calendar.current
        repeat {
            guard let earlier = calendar.date(byAdding: .month, value: -1, to: start) else { break }
            start = earlier
        } while start > now
        if let added = account.createdAt, added > start { return added }
        return start
    }

    /// What each account served since its `cycleStart`, by whole days in this phone's time zone, and the accounts
    /// whose read failed. A few reads at a time, not one per account all at once.
    private func loadCycles(_ list: [ServerAccount]) async -> (found: [Int: ServerUsage], failed: Set<Int>) {
        let day = Self.dayFormatter()
        let today = day.string(from: Date()), zone = TimeZone.current.identifier
        let asks: [(Int, String)] = list.compactMap { account in Self.cycleStart(account).map { (account.id, day.string(from: $0)) } }
        return await withTaskGroup(of: (Int, ServerUsage?).self) { group in
            func ask(_ id: Int, _ start: String) {
                group.addTask { @MainActor in
                    let query = [URLQueryItem(name: "account_id", value: String(id)), URLQueryItem(name: "start_date", value: start),
                                 URLQueryItem(name: "end_date", value: today), URLQueryItem(name: "timezone", value: zone)]
                    guard case .success(let data) = await self.api("admin/usage/stats", query: query) else { return (id, nil) }
                    return (id, ServerUsage(requests: API.int(data["total_requests"]) ?? 0, tokens: API.int(data["total_tokens"]) ?? 0,
                                            cost: API.number(data["total_account_cost"]) ?? API.number(data["total_cost"]) ?? 0))
                }
            }
            var pending = asks[...]
            for _ in 0..<Self.cycleReads { if let (id, start) = pending.popFirst() { ask(id, start) } }
            var found: [Int: ServerUsage] = [:], failed = Set<Int>()
            for await (id, usage) in group {
                if let usage { found[id] = usage } else { failed.insert(id) }
                if let (id, start) = pending.popFirst() { ask(id, start) }
            }
            return (found, failed)
        }
    }

    private static let cycleReads = 5

    private static func window(_ value: Any?) -> ServerWindow? {
        guard let w = value as? [String: Any] else { return nil }
        let stats = w["window_stats"] as? [String: Any] ?? [:]
        return ServerWindow(utilization: API.number(w["utilization"]) ?? 0, resetsAt: API.date(w["resets_at"]),
                            requests: API.int(stats["requests"]) ?? 0, tokens: API.int(stats["tokens"]) ?? 0,
                            cost: API.number(stats["cost"]) ?? 0)
    }

    // MARK: Check keys

    private func ownKeys() async -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...10 {
            guard case .success(let data) = await api("keys", query: [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page_size", value: "100")]) else { break }
            let items = API.list(data)
            all += items
            if items.count < 100 { break }
        }
        return all
    }

    /// Which account each check key on the server was opened for, by the key itself: the key is named after the
    /// account's id, which a rename on the server does not change.
    func checkKeyOwners() async -> [String: Int] {
        var owners: [String: Int] = [:]
        for item in await ownKeys() {
            guard let name = item["name"] as? String, name.hasPrefix(Self.prefix), let id = Int(name.dropFirst(Self.prefix.count)),
                  let key = item["key"] as? String, !key.contains("*") else { continue }
            owners[key] = id
        }
        return owners
    }

    /// Removes every key and group opened for checks. Returns the removed keys and what could not be removed.
    func removeCheckKeys() async -> (keys: Set<String>, failures: [String]) {
        var removed = Set<String>(), failures: [String] = []
        for item in await ownKeys() where (item["name"] as? String ?? "").hasPrefix(Self.prefix) {
            guard let id = API.int(item["id"]) else { continue }
            switch await api("keys/\(id)", method: "DELETE") {
            case .success: if let key = item["key"] as? String { removed.insert(key) }
            case .failure(let failure): failures.append("Key \(item["name"] as? String ?? ""): \(failure.message)")
            }
        }
        if case .success(let data) = await api("admin/groups/all") {
            for group in API.list(data) where (group["name"] as? String ?? "").hasPrefix(Self.prefix) {
                guard let id = API.int(group["id"]) else { continue }
                if case .failure(let failure) = await api("admin/groups/\(id)", method: "DELETE") {
                    failures.append("分组 \(group["name"] as? String ?? ""): \(failure.message)")
                }
            }
        }
        return (removed, failures)
    }

    // MARK: Writing

    /// Takes an account out of the ChatGPT group, or puts it back. Out of it, users' requests no longer reach it, and
    /// its 5-hour and 7-day auto-pause is switched off so it can be checked whatever its usage; back in, the
    /// auto-pause is on again. Bulk update merges `extra` key by key rather than replacing it.
    func setInChatGPT(_ account: ServerAccount, _ on: Bool) async -> String? {
        let verb = on ? "放回 ChatGPT 分组失败：" : "移出 ChatGPT 分组失败：", session = self.session
        guard let group = chatGPTGroupID else { return verb + "服务器上没有 ChatGPT 分组" }
        var ids = account.groupIDs.filter { $0 != group }
        if on { ids.append(group) }
        let body: [String: Any] = [
            "account_ids": [account.id],
            "group_ids": ids,
            "extra": ["auto_pause_5h_disabled": !on, "auto_pause_7d_disabled": !on],
        ]
        switch await api("admin/accounts/bulk-update", body: body) {
        case .failure(let failure):
            return verb + failure.message
        case .success(let data):
            if API.int(data["failed"]) ?? 0 > 0 {
                let reason = (data["results"] as? [[String: Any]])?.compactMap { $0["error"] as? String }.first
                return verb + (reason ?? "服务器没有改成")
            }
        }
        if current(session), let i = accounts.firstIndex(where: { $0.id == account.id }) { accounts[i].groupIDs = ids; accounts[i].autoPauseOff = !on }
        return nil
    }

    /// Deletes an upstream account from the server, with the group and key opened to check it. Returns what
    /// went wrong, or nil.
    func deleteAccount(_ account: ServerAccount) async -> String? {
        let session = self.session
        if case .failure(let failure) = await api("admin/accounts/\(account.id)", method: "DELETE") {
            return "删除账号失败：\(failure.message)"
        }
        guard current(session) else { return nil }
        accounts.removeAll { $0.id == account.id }
        let name = Self.prefix + String(account.id)
        for item in await ownKeys() where item["name"] as? String == name {
            if let id = API.int(item["id"]) { _ = await api("keys/\(id)", method: "DELETE") }
        }
        if case .success(let data) = await api("admin/groups/all"),
           let id = API.list(data).first(where: { $0["name"] as? String == name }).flatMap({ API.int($0["id"]) }) {
            _ = await api("admin/groups/\(id)", method: "DELETE")
        }
        await refresh()
        return nil
    }
}

/// The server recorder's readings of every account's windows, the last 5 weeks of them, kept in memory: the
/// phone keeps no file of its own, it asks the recorder for what is new each time.
@Observable @MainActor
final class UsageHistory {
    static let shared = UsageHistory()

    struct Window: Hashable {
        var pct: Double
        var reset: Date?
        var requests: Int
        var tokens: Int
        var cost: Double
    }

    struct Record: Hashable {
        var time: Date
        var id: Int
        var fiveHour: Window?
        var sevenDay: Window?
    }

    struct Reply {
        var records: [Record]
        var failures: Int
        var error: String?
    }

    private(set) var byAccount: [Int: [Record]] = [:]
    private var newest: Date?
    private static let kept: TimeInterval = 35 * 86400

    func records(for id: Int) -> [Record] { byAccount[id] ?? [] }

    /// Where the next read starts: after the newest reading here, or 5 weeks back the first time.
    var cursor: Date { newest ?? Date().addingTimeInterval(-Self.kept) }

    func clear() { byAccount = [:]; newest = nil }

    #if targetEnvironment(simulator)
    func demo(_ records: [Record]) {
        byAccount = Dictionary(grouping: records, by: \.id).mapValues { $0.sorted { $0.time < $1.time } }
        newest = records.map(\.time).max()
    }
    #endif

    static func reply(_ data: Data) -> Reply? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        func window(_ value: Any?) -> Window? {
            guard let w = value as? [String: Any], let pct = API.number(w["pct"]) else { return nil }
            return Window(pct: pct, reset: API.date(w["reset"]), requests: API.int(w["requests"]) ?? 0,
                          tokens: API.int(w["tokens"]) ?? 0, cost: API.number(w["cost"]) ?? 0)
        }
        let records: [Record] = (object["records"] as? [[String: Any]] ?? []).compactMap { row in
            guard let id = API.int(row["id"]), let time = API.date(row["time"]) else { return nil }
            return Record(time: time, id: id, fiveHour: window(row["fiveHour"]), sevenDay: window(row["sevenDay"]))
        }
        return Reply(records: records, failures: API.int(object["failures"]) ?? 0,
                     error: (object["error"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// Adds what is new, and lets go of what is older than 5 weeks for every account, not only those that had
    /// something new.
    func merge(_ reply: Reply) {
        let since = Date().addingTimeInterval(-Self.kept)
        var added: [Int: [Record]] = [:]
        for record in reply.records where record.time > since { added[record.id, default: []].append(record) }
        var next = byAccount, changed = false
        for (id, records) in added {
            let known = Set((next[id] ?? []).map(\.time))
            let fresh = records.filter { !known.contains($0.time) }
            guard !fresh.isEmpty else { continue }
            next[id] = ((next[id] ?? []) + fresh).sorted { $0.time < $1.time }
            changed = true
        }
        // Each account's records are in time order: one whose oldest is still inside the 5 weeks has nothing to drop.
        for (id, records) in next where (records.first?.time ?? .distantFuture) <= since {
            let kept = records.filter { $0.time > since }
            next[id] = kept.isEmpty ? nil : kept
            changed = true
        }
        if changed { byAccount = next }
        if let latest = reply.records.map(\.time).max() { newest = max(newest ?? .distantPast, latest) }
    }
}
