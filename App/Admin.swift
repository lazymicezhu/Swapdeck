import Foundation
import AppKit
import Observation

/// The site owner's view of the Lazymice relay (sub2api's /api/v1/admin): server load, every upstream account's
/// quota windows and subscription, who used what — and opening the one-account group and key a Ciallo or
/// fingerprint check needs, which used to be done by hand on the website.
struct ServerWindow: Hashable {
    var utilization: Double
    var resetsAt: Date?
    var requests: Int
    var tokens: Int
    var cost: Double
}

/// Requests, tokens and cost over some days.
struct ServerUsage: Hashable, Sendable {
    var requests: Int
    var tokens: Int
    var cost: Double
}

struct ServerAccount: Identifiable, Hashable {
    var id: Int
    var name: String
    var platform: String
    var status: String
    var schedulable: Bool
    var email: String?
    var planType: String?
    /// The upstream subscription's end (ChatGPT's entitlement), as sub2api last read it.
    var subscriptionExpires: Date?
    /// The expiry the owner set on the account in sub2api.
    var expiresAt: Date?
    var rateLimitReset: Date?
    var groupIDs: [Int]
    /// The proxy its requests go out through; nil goes out from the server's own address.
    var proxyID: Int?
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
    var display: String { username.isEmpty ? String(Sub2API.shortName(email).split(separator: "@").first ?? "") : username }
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
    /// Groups and keys this app opens for checks carry this prefix, so they can be told apart and cleaned up.
    static let prefix = "ciallo-"

    private let defaults = UserDefaults.standard
    /// Where the admin's tokens are in `Secrets`: this store's own, or the Codex relay sign-in's when that
    /// account is the admin (shared rather than copied, so a rotated refresh token stays valid for both).
    private var accessKey: String { didSet { defaults.set(accessKey, forKey: "admin.accessKey") } }
    private var refreshKey: String { didSet { defaults.set(refreshKey, forKey: "admin.refreshKey") } }
    private static let ownAccess = "sub2api.admin", ownRefresh = "sub2api.admin-refresh"

    private(set) var email: String?
    private(set) var signedIn = false
    private(set) var checking = false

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
    /// What the whole server cost in each clock hour (the start of the hour), every group and key, over the last
    /// 90 days; empty until read. 号池's chart.
    private(set) var hourlyCost: [Date: Double] = [:]
    /// Bytes to and from each proxy, from the server's counters (server/traffic) through the recorder; nil until
    /// read, or when the server has no counters.
    private(set) var traffic: ProxyTraffic?
    var rankDays = 1 { didSet { if rankDays != oldValue { Task { await loadUsers() } } } }
    private(set) var refreshing = false
    private(set) var refreshedAt: Date?
    var message: String?

    /// The Dev edition only: the released app has no entry to any of this and ships without the check scripts.
    static let available = BuildInfo.isDev

    private init() {
        accessKey = defaults.string(forKey: "admin.accessKey") ?? Self.ownAccess
        refreshKey = defaults.string(forKey: "admin.refreshKey") ?? Self.ownRefresh
    }

    // MARK: Session

    /// Finds an admin session: the saved one, else a Codex relay sign-in whose account is an admin.
    func detect() async {
        guard !checking else { return }
        checking = true
        defer { checking = false }
        if await adopt(access: accessKey, refresh: refreshKey) { return }
        for profile in CodexStore.shared.profiles where profile.isSub2API {
            if await adopt(access: profile.sub2apiAccount, refresh: profile.sub2apiRefreshAccount) { return }
        }
        signedIn = false
    }

    private func adopt(access: String, refresh: String) async -> Bool {
        guard Secrets.get(access) != nil || Secrets.get(refresh) != nil else { return false }
        let oldAccess = accessKey, oldRefresh = refreshKey
        accessKey = access; refreshKey = refresh
        if case .success(let me) = await api("user/profile"), (me["role"] as? String) == "admin" {
            email = me["email"] as? String
            signedIn = true
            return true
        }
        accessKey = oldAccess; refreshKey = oldRefresh
        return false
    }

    enum SignInStep { case done, needsCode(String), failed(String) }

    func signIn(email: String, password: String) async -> SignInStep {
        switch await Sub2API.login(email: Sub2API.account(email), password: password) {
        case .success(.tokens(let tokens)): return await finish(tokens)
        case .success(.needsCode(let temp)): return .needsCode(temp)
        case .failure(let failure): return .failed(failure.message)
        }
    }

    func signIn(tempToken: String, code: String) async -> SignInStep {
        switch await Sub2API.login2FA(tempToken: tempToken, code: code.trimmingCharacters(in: .whitespaces)) {
        case .success(let tokens): return await finish(tokens)
        case .failure(let failure): return .failed(failure.message)
        }
    }

    private func finish(_ tokens: Sub2API.Tokens) async -> SignInStep {
        do { try Secrets.set([Self.ownAccess: tokens.access, Self.ownRefresh: tokens.refresh]) } catch { return .failed("登录信息无法保存") }
        if await adopt(access: Self.ownAccess, refresh: Self.ownRefresh) {
            await refresh()
            return .done
        }
        try? Secrets.set([Self.ownAccess: nil, Self.ownRefresh: nil])
        return .failed("这个账号不是站点管理员。")
    }

    func signOut() {
        // A Codex relay sign-in is left alone; only this store's own tokens are removed.
        try? Secrets.set([Self.ownAccess: nil, Self.ownRefresh: nil])
        accessKey = Self.ownAccess; refreshKey = Self.ownRefresh
        signedIn = false; email = nil
        accounts = []; accountsRead = false; chatGPTGroupID = nil; overview = nil; ranking = []; usersNote = nil; recent = []; hourlyCost = [:]
        traffic = nil
    }

    /// An authorized call; an expired access token is renewed once.
    func api(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: [String: Any]? = nil) async -> Result<[String: Any], Sub2API.Failure> {
        let used = Secrets.get(accessKey)
        if let used {
            let result = await Sub2API.call(path, method: method, query: query, body: body, token: used)
            guard case .failure(let failure) = result, failure.status == 401 else { return result }
        }
        guard let renewed = await token(replacing: used ?? "") else { return .failure(Self.expired) }
        return await Sub2API.call(path, method: method, query: query, body: body, token: renewed)
    }

    private static let expired = Sub2API.Failure(status: 401, message: "登录已失效，请重新登录。")

    /// The renewal under way, for the refresh token it was started with.
    private var renewal: (refreshKey: String, task: Task<String?, Never>)?

    /// The access token. Given `expired`, the one the server just turned away, a renewed one instead: renewed here
    /// unless another call already did so meanwhile, and calls that find it expired together share one renewal —
    /// the refresh token is replaced each time it is used, so a second renewal with the same one would fail. Nil
    /// when signed out or it cannot be renewed.
    func token(replacing expired: String? = nil) async -> String? {
        let current = Secrets.get(accessKey)
        guard let expired else { return current }
        if let current, current != expired { return current }
        if let renewal, renewal.refreshKey == refreshKey { return await renewal.task.value }
        let access = accessKey, refreshing = refreshKey
        let task = Task<String?, Never> {
            guard let refresh = Secrets.get(refreshing), case .success(let renewed) = await Sub2API.refresh(refresh) else { return nil }
            do { try Secrets.set([access: renewed.access, refreshing: renewed.refresh ?? refresh]) } catch {
                // The old refresh token is spent; this one works until the app quits.
                NSLog("Swapdeck: renewed admin tokens could not be saved: \(error)")
            }
            return renewed.access
        }
        renewal = (refreshing, task)
        let token = await task.value
        if renewal?.refreshKey == refreshing { renewal = nil }
        return token
    }

    /// A call to the check service beside the relay, signed in as this admin; an expired token is renewed once.
    func checks(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil) async -> Result<Data, Sub2API.Failure> {
        let used = Secrets.get(accessKey)
        if let used {
            let result = await Sub2API.checks(path, method: method, query: query, body: body, token: used)
            guard case .failure(let failure) = result, failure.status == 401 else { return result }
        }
        guard let renewed = await token(replacing: used ?? "") else { return .failure(Self.expired) }
        return await Sub2API.checks(path, method: method, query: query, body: body, token: renewed)
    }

    // MARK: Reading

    /// Reads everything again. Asked while a read is under way, it reads once more when that one ends, so what
    /// a check that just finished used is never missed.
    func refresh() async {
        guard signedIn else { return }
        if refreshing { again = true; return }
        refreshing = true
        message = nil
        defer { refreshing = false; refreshedAt = Date() }
        repeat {
            again = false
            async let a: Void = loadAccounts()
            async let b: Void = loadOverview()
            async let c: Void = loadUsers()
            async let d: Void = loadGroups()
            async let e: Void = loadHourlyCost()
            _ = await (a, b, c, d, e)
            // After the others, so a renewed token is the one it goes with.
            async let f: Void = loadHistory()
            async let g: Void = loadTraffic()
            _ = await (f, g)
        } while again && signedIn
        // The checks live on the server too: read once signed in, if the page asked before that.
        if !CheckStore.shared.loaded { await CheckStore.shared.load() }
        await CheckStore.shared.follow(accounts)
        RemovedAccounts.shared.update()
    }

    private var again = false

    /// What the server's recorder read since last time, into UsageHistory: it goes on reading while this Mac
    /// sleeps, and while it is up to date this Mac writes no readings of its own. Out of reach, this Mac records.
    private func loadHistory() async {
        let history = UsageHistory.shared
        guard let token = Secrets.get(accessKey),
              let data = await Sub2API.recorder("history", query: [URLQueryItem(name: "since", value: Self.isoPlain.string(from: history.remoteCursor))], token: token),
              let reply = try? JSONDecoder.iso.decode(UsageHistory.RemoteReply.self, from: data) else {
            history.remoteFresh = false
            return
        }
        history.merge(reply)
        if reply.failures >= 3 {
            message = "服务器记录器已连续 \(reply.failures) 次没读到额度" + (reply.error.map { "：\($0)" } ?? "")
        }
    }

    /// The proxies' traffic. A failed read keeps what was read before.
    private func loadTraffic() async {
        guard let token = Secrets.get(accessKey),
              let data = await Sub2API.recorder("traffic", token: token),
              let reply = try? JSONDecoder().decode(ProxyTraffic.self, from: data) else { return }
        traffic = reply
    }

    /// Finds the ChatGPT group by name, whatever its case. A failed read keeps what was found before.
    private func loadGroups() async {
        guard case .success(let data) = await api("admin/groups/all") else { return }
        chatGPTGroupID = Sub2API.list(data)
            .first { ($0["name"] as? String)?.trimmingCharacters(in: .whitespaces).lowercased() == "chatgpt" }
            .flatMap { Sub2API.int($0["id"]) }
    }

    private func loadAccounts() async {
        var rows: [[String: Any]] = []
        var page = 1, more = true
        while more && page <= 10 {
            let query = [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page_size", value: "100")]
            switch await api("admin/accounts", query: query) {
            case .success(let data):
                let items = Sub2API.list(data)
                rows += items
                more = items.count == 100
                page += 1
            case .failure(let failure):
                message = "读取账号失败：\(failure.message)"
                return
            }
        }
        var list = rows.compactMap(Self.account)
        let ids = list.map(\.id)
        async let usage = api("admin/accounts/usage/batch", body: ["account_ids": ids])
        async let today = api("admin/accounts/today-stats/batch", body: ["account_ids": ids])
        async let busy = api("admin/ops/concurrency")
        let read = list
        async let cycles = loadCycles(read)
        // A batch that failed leaves each account what the last read gave it, rather than nothing.
        let usageMap = (try? await usage.get()).map { $0["usage"] as? [String: Any] ?? [:] }
        let todayMap = (try? await today.get()).map { $0["stats"] as? [String: Any] ?? [:] }
        let busyMap = (try? await busy.get()).map { $0["account"] as? [String: Any] ?? [:] }
        let cycleMap = await cycles
        let before = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for i in list.indices {
            let key = String(list[i].id), old = before[list[i].id]
            if let usageMap {
                if let info = usageMap[key] as? [String: Any] {
                    list[i].fiveHour = Self.window(info["five_hour"])
                    list[i].sevenDay = Self.window(info["seven_day"])
                }
            } else {
                list[i].fiveHour = old?.fiveHour
                list[i].sevenDay = old?.sevenDay
            }
            if let todayMap {
                if let stats = todayMap[key] as? [String: Any] {
                    list[i].todayRequests = Sub2API.int(stats["requests"])
                    list[i].todayTokens = Sub2API.int(stats["tokens"])
                    list[i].todayCost = JSON.number(stats["cost"])
                }
            } else {
                list[i].todayRequests = old?.todayRequests
                list[i].todayTokens = old?.todayTokens
                list[i].todayCost = old?.todayCost
            }
            if let busyMap {
                if let load = busyMap[key] as? [String: Any] {
                    list[i].inUse = Sub2API.int(load["current_in_use"])
                    list[i].capacity = Sub2API.int(load["max_capacity"])
                }
            } else {
                list[i].inUse = old?.inUse
                list[i].capacity = old?.capacity
            }
            list[i].cycle = cycleMap[list[i].id] ?? old?.cycle
        }
        accounts = list
        accountsRead = true
        // Readings carried over from the last read are not new ones.
        if usageMap != nil { UsageHistory.shared.record(list) }
    }

    private func loadOverview() async {
        switch await api("admin/ops/dashboard/overview") {
        case .success(let data):
            let system = data["system_metrics"] as? [String: Any] ?? [:]
            let qps = data["qps"] as? [String: Any] ?? [:]
            overview = ServerOverview(
                healthScore: Sub2API.int(data["health_score"]),
                cpu: JSON.number(system["cpu_usage_percent"]),
                memoryUsedMB: Sub2API.int(system["memory_used_mb"]), memoryTotalMB: Sub2API.int(system["memory_total_mb"]),
                memoryPercent: JSON.number(system["memory_usage_percent"]),
                dbOK: system["db_ok"] as? Bool, redisOK: system["redis_ok"] as? Bool,
                queueDepth: Sub2API.int(system["concurrency_queue_depth"]),
                qps: JSON.number(qps["current"]), qpsPeak: JSON.number(qps["peak"]),
                ttftP50: Sub2API.int((data["ttft"] as? [String: Any])?["p50_ms"]),
                durationP50: Sub2API.int((data["duration"] as? [String: Any])?["p50_ms"]),
                requests: Sub2API.int(data["request_count_total"]), tokens: Sub2API.int(data["token_consumed"]))
            overviewNote = nil
        case .failure(let failure):
            overview = nil
            overviewNote = "读不到服务器负载（\(failure.message)）。需要在 sub2api 里开启运维监控。"
        }
    }

    /// The server's cost by clock hour. sub2api names each hour in its database's time zone ("2026-12-07 15:00"),
    /// Asia/Hong_Kong on this server; a failed read keeps what was read before.
    private func loadHourlyCost() async {
        let day = Self.dayInDatabase
        let end = Date(), start = end.addingTimeInterval(-89 * 86400)
        let query = [URLQueryItem(name: "start_date", value: day.string(from: start)), URLQueryItem(name: "end_date", value: day.string(from: end)),
                     URLQueryItem(name: "granularity", value: "hour"), URLQueryItem(name: "timezone", value: Self.databaseZone.identifier)]
        guard case .success(let data) = await api("admin/dashboard/trend", query: query) else { return }
        var out: [Date: Double] = [:]
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = Self.databaseZone
        for row in data["trend"] as? [[String: Any]] ?? [] {
            let n = (row["date"] as? String ?? "").split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            guard n.count >= 4, let hour = calendar.date(from: DateComponents(year: n[0], month: n[1], day: n[2], hour: n[3])) else { continue }
            out[hour, default: 0] += JSON.number(row["cost"]) ?? JSON.number(row["actual_cost"]) ?? 0
        }
        hourlyCost = out
    }

    static let databaseZone = TimeZone(identifier: "Asia/Hong_Kong") ?? .current

    /// The server's users who used anything in the chosen days, with what they used, users since deleted on the server
    /// included. Users with nothing are left out. A read that ends after the days were switched is dropped.
    func loadUsers() async {
        guard signedIn else { return }
        let days = rankDays
        let day = Self.dayHere
        let end = Date(), start = Calendar.current.date(byAdding: .day, value: -(days - 1), to: end) ?? end
        let range = [URLQueryItem(name: "start_date", value: day.string(from: start)), URLQueryItem(name: "end_date", value: day.string(from: end)),
                     URLQueryItem(name: "timezone", value: TimeZone.current.identifier)]
        async let rank = api("admin/dashboard/users-ranking", query: range + [URLQueryItem(name: "limit", value: "50")])
        async let logs = api("admin/usage", query: [URLQueryItem(name: "page", value: "1"), URLQueryItem(name: "page_size", value: "40"),
                                                    URLQueryItem(name: "timezone", value: TimeZone.current.identifier)])
        let ranked = await rank
        if days == rankDays {
            switch ranked {
            case .success(let data):
                ranking = (data["ranking"] as? [[String: Any]] ?? []).compactMap { row in
                    guard let id = Sub2API.int(row["user_id"]) else { return nil }
                    return ServerUserRank(id: id, email: row["email"] as? String ?? "", username: row["username"] as? String ?? "",
                                          cost: JSON.number(row["actual_cost"]) ?? 0, requests: Sub2API.int(row["requests"]) ?? 0,
                                          tokens: Sub2API.int(row["tokens"]) ?? 0)
                }
                .filter { $0.requests > 0 || $0.cost > 0 }
                .sorted { ($0.cost, $0.requests, $1.display) > ($1.cost, $1.requests, $0.display) }
                // The server's totals cover every user, also any past the 50 the ranking returns.
                rankingCost = JSON.number(data["total_actual_cost"]) ?? ranking.reduce(0) { $0 + $1.cost }
                rankingRequests = Sub2API.int(data["total_requests"]) ?? ranking.reduce(0) { $0 + $1.requests }
                usersNote = nil
            case .failure(let failure):
                usersNote = "读取用户失败：\(failure.message)，下面是上次读到的。"
            }
        }
        if case .success(let data) = await logs {
            recent = Sub2API.list(data).compactMap { row in
                guard let id = Sub2API.int(row["id"]), let at = Self.date(row["created_at"]) else { return nil }
                let user = row["user"] as? [String: Any]
                let name = (user?["username"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? Sub2API.shortName(user?["email"] as? String ?? "#\(Sub2API.int(row["user_id"]) ?? 0)")
                return ServerRequest(id: id, at: at, user: name, accountID: Sub2API.int(row["account_id"]) ?? 0, model: row["model"] as? String ?? "—",
                                     input: Sub2API.int(row["input_tokens"]) ?? 0, output: Sub2API.int(row["output_tokens"]) ?? 0,
                                     cached: Sub2API.int(row["cache_read_tokens"]) ?? 0,
                                     cost: JSON.number(row["actual_cost"]) ?? JSON.number(row["total_cost"]) ?? 0,
                                     durationMs: Sub2API.int(row["duration_ms"]))
            }
        }
    }

    // MARK: Parsing

    /// Only the fields shown are taken: the row's `credentials` also holds the account's tokens, which are not kept.
    private static func account(_ row: [String: Any]) -> ServerAccount? {
        guard let id = Sub2API.int(row["id"]) else { return nil }
        let credentials = row["credentials"] as? [String: Any] ?? [:]
        func text(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }
        return ServerAccount(
            id: id, name: row["name"] as? String ?? "#\(id)", platform: row["platform"] as? String ?? "",
            status: row["status"] as? String ?? "", schedulable: row["schedulable"] as? Bool ?? true,
            email: text(credentials["email"]) ?? text(row["parent_email"]),
            planType: text(credentials["plan_type"]) ?? text(row["parent_plan_type"]),
            subscriptionExpires: date(credentials["subscription_expires_at"]) ?? date(row["parent_subscription_expires_at"]),
            expiresAt: date(row["expires_at"]), rateLimitReset: date(row["rate_limit_reset_at"]),
            groupIDs: (row["group_ids"] as? [Any] ?? []).compactMap(Sub2API.int),
            proxyID: Sub2API.int(row["proxy_id"]),
            createdAt: date(row["created_at"]))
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

    /// What each account served since its `cycleStart`, by whole days in this Mac's time zone. A few accounts are
    /// asked at a time, not all at once.
    private func loadCycles(_ list: [ServerAccount]) async -> [Int: ServerUsage] {
        let day = Self.dayHere
        let today = day.string(from: Date()), zone = TimeZone.current.identifier
        let asks: [(Int, String)] = list.compactMap { account in Self.cycleStart(account).map { (account.id, day.string(from: $0)) } }
        return await withTaskGroup(of: (Int, ServerUsage?).self) { group in
            var pending = asks.makeIterator()
            func add() {
                guard let (id, start) = pending.next() else { return }
                group.addTask { @MainActor in
                    let query = [URLQueryItem(name: "account_id", value: String(id)), URLQueryItem(name: "start_date", value: start),
                                 URLQueryItem(name: "end_date", value: today), URLQueryItem(name: "timezone", value: zone)]
                    guard case .success(let data) = await self.api("admin/usage/stats", query: query) else { return (id, nil) }
                    return (id, ServerUsage(requests: Sub2API.int(data["total_requests"]) ?? 0, tokens: Sub2API.int(data["total_tokens"]) ?? 0,
                                            cost: JSON.number(data["total_account_cost"]) ?? JSON.number(data["total_cost"]) ?? 0))
                }
            }
            for _ in 0..<5 { add() }
            var found: [Int: ServerUsage] = [:]
            for await (id, usage) in group {
                if let usage { found[id] = usage }
                add()
            }
            return found
        }
    }

    /// yyyy-MM-dd as the server reads it, in the Gregorian calendar whatever this Mac's calendar is: in this Mac's
    /// time zone, and in the server database's.
    private static let dayHere = dayFormatter(.autoupdatingCurrent), dayInDatabase = dayFormatter(databaseZone)

    private static func dayFormatter(_ zone: TimeZone) -> DateFormatter {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian); f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = zone; f.dateFormat = "yyyy-MM-dd"
        return f
    }

    private static func window(_ value: Any?) -> ServerWindow? {
        guard let w = value as? [String: Any] else { return nil }
        let stats = w["window_stats"] as? [String: Any] ?? [:]
        return ServerWindow(utilization: JSON.number(w["utilization"]) ?? 0, resetsAt: date(w["resets_at"]),
                            requests: Sub2API.int(stats["requests"]) ?? 0, tokens: Sub2API.int(stats["tokens"]) ?? 0,
                            cost: JSON.number(stats["cost"]) ?? 0)
    }

    nonisolated(unsafe) private static let isoPlain = ISO8601DateFormatter()
    nonisolated(unsafe) private static let isoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    /// Strings already read, so the same record's time is parsed once rather than on every redraw (ISO8601DateFormatter
    /// is slow, and the lists and lanes ask for hundreds of record times each time they draw).
    nonisolated(unsafe) private static var parsed: [String: Date?] = [:]
    nonisolated private static let parsedLock = NSLock()

    /// An RFC 3339 string, or Unix seconds.
    nonisolated static func date(_ value: Any?) -> Date? {
        if let s = value as? String, !s.isEmpty {
            parsedLock.lock()
            let known = parsed[s]
            parsedLock.unlock()
            if let known { return known }
            var d = isoFraction.date(from: s) ?? isoPlain.date(from: s)
            if d == nil, let n = Double(s), n > 0 { d = Date(timeIntervalSince1970: n) }
            parsedLock.lock()
            if parsed.count > 20_000 { parsed.removeAll(keepingCapacity: true) }
            parsed[s] = .some(d)
            parsedLock.unlock()
            return d
        }
        if let n = JSON.number(value), n > 0 { return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n) }
        return nil
    }

    // MARK: Check keys

    /// Check keys are opened by the check service on the server (server/checks), in the caller's name, the same
    /// way this app once did: a group `ciallo-<account id>` holding only that account, and a key in it.

    private func ownKeys() async -> [[String: Any]] {
        var all: [[String: Any]] = []
        for page in 1...10 {
            guard case .success(let data) = await api("keys", query: [URLQueryItem(name: "page", value: String(page)), URLQueryItem(name: "page_size", value: "100")]) else { break }
            let items = Sub2API.list(data)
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

    /// Removes every key and group this app opened for checks. Returns the removed keys, so they can be dropped
    /// from the local list, and what could not be removed.
    func removeCheckKeys() async -> (keys: Set<String>, failures: [String]) {
        var removed = Set<String>(), failures: [String] = []
        for item in await ownKeys() where (item["name"] as? String ?? "").hasPrefix(Self.prefix) {
            guard let id = Sub2API.int(item["id"]) else { continue }
            switch await api("keys/\(id)", method: "DELETE") {
            case .success: if let key = item["key"] as? String { removed.insert(key) }
            case .failure(let failure): failures.append("Key \(item["name"] as? String ?? ""): \(failure.message)")
            }
        }
        if case .success(let data) = await api("admin/groups/all") {
            for group in Sub2API.list(data) where (group["name"] as? String ?? "").hasPrefix(Self.prefix) {
                guard let id = Sub2API.int(group["id"]) else { continue }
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
    /// auto-pause is on again with the thresholds it had. The auto-pause is only ever changed here, by this click:
    /// an account that is outside the group for another reason keeps the setting it has. Bulk update is used because
    /// it merges `extra` key by key rather than replacing it. Returns what went wrong, or nil.
    func setInChatGPT(_ account: ServerAccount, _ on: Bool) async -> String? {
        let verb = on ? "放回 ChatGPT 分组失败：" : "移出 ChatGPT 分组失败："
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
            if Sub2API.int(data["failed"]) ?? 0 > 0 {
                let reason = (data["results"] as? [[String: Any]])?.compactMap { $0["error"] as? String }.first
                return verb + (reason ?? "服务器没有改成")
            }
        }
        if let i = accounts.firstIndex(where: { $0.id == account.id }) { accounts[i].groupIDs = ids }
        return nil
    }

    /// Deletes an upstream account from the server, with the group and key opened here to check it. Returns
    /// what went wrong, or nil.
    func deleteAccount(_ account: ServerAccount) async -> String? {
        if case .failure(let failure) = await api("admin/accounts/\(account.id)", method: "DELETE") {
            return "删除账号失败：\(failure.message)"
        }
        accounts.removeAll { $0.id == account.id }
        // Its check group and key are no use without it; a failure here only leaves them for 清理.
        let name = Self.prefix + String(account.id)
        for item in await ownKeys() where item["name"] as? String == name {
            if let id = Sub2API.int(item["id"]) { _ = await api("keys/\(id)", method: "DELETE") }
        }
        if case .success(let data) = await api("admin/groups/all"),
           let id = Sub2API.list(data).first(where: { $0["name"] as? String == name }).flatMap({ Sub2API.int($0["id"]) }) {
            _ = await api("admin/groups/\(id)", method: "DELETE")
        }
        await refresh()
        return nil
    }
}
