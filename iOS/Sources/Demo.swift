import Foundation

#if targetEnvironment(simulator)
/// Made-up accounts, checks and readings, the same as the preview's, for looking at the pages in the simulator
/// without a server: launched with SWAPDECK_DEMO=1. Nothing here is built into the phone.
@MainActor
enum Demo {
    private struct Plan {
        var name: String
        var email: String
        var h5: Double
        var d7: Double
        /// Seconds to each reset; nil for a 5-hour window not started.
        var r5: TimeInterval?
        var r7: TimeInterval
        var daysLeft: Double
        var todayCost: Double
        var todayRequests: Int
        var checks: Int
        var prints = 0
        var serving = true
        var full5 = 14.0
        var full7 = 49.0
    }

    private static func hm(_ h: Double, _ m: Double = 0) -> TimeInterval { h * 3600 + m * 60 }

    private static let plans: [Plan] = [
        Plan(name: "alleneparvejpex@gmail.com", email: "alleneparvejpex@gmail.com", h5: 1, d7: 0, r5: hm(4, 51), r7: hm(6 * 24 + 2),
             daysLeft: 17, todayCost: 3.10, todayRequests: 48, checks: 16),
        Plan(name: "annesskatrina+1@gmail.com", email: "annesskatrina+1@gmail.com", h5: 1, d7: 0, r5: hm(4, 37), r7: hm(6 * 24 + 9),
             daysLeft: 6, todayCost: 5.62, todayRequests: 77, checks: 29, prints: 2, full5: 12, full7: 44),
        Plan(name: "b43669403zy@hotmail.com", email: "b43669403zy@hotmail.com", h5: 20, d7: 62, r5: hm(1, 35), r7: hm(2 * 24 + 7),
             daysLeft: 23, todayCost: 9.87, todayRequests: 142, checks: 13),
        Plan(name: "cherriebia7wv@gmail.com", email: "cherriebia7wv@gmail.com", h5: 0, d7: 0, r5: nil, r7: hm(5 * 24 + 22),
             daysLeft: 1, todayCost: 0.86, todayRequests: 12, checks: 17),
        Plan(name: "ericano679qk@gmail.com", email: "ericano679qk@gmail.com", h5: 61, d7: 67, r5: hm(0, 52), r7: hm(24 + 16),
             daysLeft: 23, todayCost: 11.40, todayRequests: 163, checks: 8, full5: 15, full7: 52),
        Plan(name: "joyclntt@gmail.com", email: "joyclntt@gmail.com", h5: 11, d7: 72, r5: hm(2, 49), r7: hm(4 * 24),
             daysLeft: 23, todayCost: 24.89, todayRequests: 371, checks: 6, prints: 3),
        Plan(name: "moseley19883infz@gmx.com", email: "moseley19883infz@gmx.com", h5: 0, d7: 81, r5: hm(2, 22), r7: hm(20, 30),
             daysLeft: 23, todayCost: 2.98, todayRequests: 85, checks: 15),
        Plan(name: "GPT(母号)-slothmice@gmail.com", email: "slothmice@gmail.com", h5: 0, d7: 0, r5: hm(4, 23), r7: hm(2, 33),
             daysLeft: 59, todayCost: 0.04, todayRequests: 1, checks: 8, serving: false),
    ]

    private static let reply = "Ciallo～(∠・ω< )⌒★ 我是 ChatGPT，一个由 OpenAI 训练的大型语言模型。今天有什么可以帮你的？"
    private static let group = 2

    static func load() {
        var random = Random(seed: 7)
        let now = Date()
        var accounts: [ServerAccount] = []
        var readings: [UsageHistory.Record] = []
        for (index, plan) in plans.enumerated() {
            let id = index + 1
            let built = history(plan, id: id, now: now, random: &random)
            readings += built.records
            let fiveCost = built.five, weekCost = built.week
            let five = plan.r5.map { ServerWindow(utilization: plan.h5, resetsAt: now.addingTimeInterval($0),
                                                  requests: Int(fiveCost * 13), tokens: Int(fiveCost * 13 * 31_000), cost: fiveCost) }
                ?? ServerWindow(utilization: 0, resetsAt: nil, requests: 0, tokens: 0, cost: 0)
            let week = ServerWindow(utilization: plan.d7, resetsAt: now.addingTimeInterval(plan.r7),
                                    requests: Int(weekCost * 30), tokens: Int(weekCost * 30 * 30_000), cost: weekCost)
            let cycleCost = weekCost + Double(index % 3) * 6.2 + 4.1
            accounts.append(ServerAccount(
                id: id, name: plan.name, platform: "openai", type: "oauth", status: "active", schedulable: plan.serving, error: "",
                email: plan.email, planType: "plus",
                subscriptionExpires: now.addingTimeInterval(plan.daysLeft * 86400 + 5 * 3600), expiresAt: nil, rateLimitReset: nil,
                lastUsed: now.addingTimeInterval(-Double(index * 140 + 20)), groupIDs: plan.serving ? [group] : [5],
                autoPauseOff: !plan.serving, fiveHour: five, sevenDay: week,
                todayRequests: plan.todayRequests, todayTokens: plan.todayRequests * 26_400, todayCost: plan.todayCost,
                createdAt: now.addingTimeInterval(-40 * 86400), cycle: ServerUsage(requests: Int(cycleCost * 31), tokens: Int(cycleCost * 3_900_000), cost: cycleCost),
                inUse: plan.name.hasPrefix("joy") || plan.name.hasPrefix("eric") ? 1 : 0, capacity: 7))
        }

        let overview = ServerOverview(healthScore: 98, cpu: 23, memoryUsedMB: 3277, memoryTotalMB: 7987, memoryPercent: 41, dbOK: true,
                                      redisOK: true, queueDepth: 0, qps: 0.3, qpsPeak: 1.4, tps: 1180, errorRate: 0.002, sla: 99.8,
                                      ttftP50: 1800, durationP50: 6400, requests: 312, tokens: 18_200_000)
        let ranking = [
            ServerUserRank(id: 1, email: "lazymicezhu@gmail.com", username: "lazymice", cost: 21.38, requests: 312, tokens: 12_400_000),
            ServerUserRank(id: 2, email: "kiri.w@outlook.com", username: "kiri", cost: 14.02, requests: 205, tokens: 8_100_000),
            ServerUserRank(id: 3, email: "ahao2049@qq.com", username: "ahao", cost: 10.77, requests: 168, tokens: 6_600_000),
            ServerUserRank(id: 4, email: "momo.sh@gmail.com", username: "momo", cost: 7.46, requests: 121, tokens: 4_300_000),
            ServerUserRank(id: 5, email: "xinxin@163.com", username: "xin", cost: 5.13, requests: 93, tokens: 3_100_000),
        ]
        let recent = [
            ServerRequest(id: 905, at: now.addingTimeInterval(-8), user: "lazymice", accountID: 6, model: "gpt-5.1-codex",
                          input: 6_300, output: 812, cached: 105_900, cost: 0.0631, durationMs: 4_200),
            ServerRequest(id: 904, at: now.addingTimeInterval(-20), user: "kiri", accountID: 5, model: "gpt-5.1",
                          input: 2_100, output: 1_400, cached: 38_400, cost: 0.0214, durationMs: 7_900),
            ServerRequest(id: 903, at: now.addingTimeInterval(-53), user: "ahao", accountID: 3, model: "gpt-5.1-codex-mini",
                          input: 12_800, output: 233, cached: 0, cost: 0.0049, durationMs: 1_600),
            ServerRequest(id: 902, at: now.addingTimeInterval(-76), user: "lazymice", accountID: 6, model: "gpt-5.1-codex",
                          input: 904, output: 2_700, cached: 112_300, cost: 0.0498, durationMs: 11_300),
            ServerRequest(id: 901, at: now.addingTimeInterval(-108), user: "momo", accountID: 2, model: "gpt-5.1",
                          input: 3_400, output: 640, cached: 21_000, cost: 0.0133, durationMs: 3_100),
        ]
        AdminStore.shared.demo(email: "lazymicezhu@gmail.com", accounts: accounts, group: group, overview: overview,
                               ranking: ranking, recent: recent, hourlyCost: hourly(now, random: &random))
        UsageHistory.shared.demo(readings)
        checks(now, random: &random)
    }

    // MARK: Readings

    /// Five weeks of readings every half hour: 5-hour windows one after another with gaps (longer at night), each
    /// 7-day window the sum of the 5-hour ones in it; the current two end where the plan says.
    private static func history(_ plan: Plan, id: Int, now: Date, random: inout Random)
        -> (records: [UsageHistory.Record], five: Double, week: Double) {
        let from = now.addingTimeInterval(-35 * 86400)
        struct Win { var start: Date; var end: Date; var cost: Double; var full: Double }
        var fives: [Win] = []
        let currentFull5 = plan.full5 * random.next(0.92, 1.08)
        var cursor: Date
        if let r5 = plan.r5 {
            let end = now.addingTimeInterval(r5)
            fives.append(Win(start: end.addingTimeInterval(-5 * 3600), end: end, cost: plan.h5 / 100 * currentFull5, full: currentFull5))
            cursor = end.addingTimeInterval(-5 * 3600)
        } else {
            cursor = now.addingTimeInterval(-random.next(3600, 3 * 3600))
        }
        while cursor > from {
            var end = cursor.addingTimeInterval(-random.next(600, 3 * 3600))
            let hour = Calendar.current.component(.hour, from: end)
            if (2...8).contains(hour) { end = end.addingTimeInterval(-Double(hour - 1) * 3600) }
            let full = plan.full5 * random.next(0.85, 1.15)
            fives.append(Win(start: end.addingTimeInterval(-5 * 3600), end: end, cost: full * random.next(0.15, 0.85), full: full))
            cursor = end.addingTimeInterval(-5 * 3600)
        }
        fives.reverse()

        // Weeks, newest last, and the 5-hour windows that started in each.
        let currentEnd = now.addingTimeInterval(plan.r7)
        var weeks: [Win] = []
        for k in (0..<6).reversed() {
            let end = currentEnd.addingTimeInterval(-Double(k) * 7 * 86400)
            weeks.append(Win(start: end.addingTimeInterval(-7 * 86400), end: end, cost: 0, full: plan.full7 * random.next(0.9, 1.1)))
        }
        for w in weeks.indices {
            let inside = fives.indices.filter { fives[$0].start >= weeks[w].start && fives[$0].start < weeks[w].end }
            let sum = inside.reduce(0) { $0 + fives[$1].cost }
            if w == weeks.count - 1 {
                // The current week ends at the plan's percent: what came before the current 5-hour window is scaled to it.
                let target = max(plan.d7 / 100 * weeks[w].full, plan.r5 == nil ? 0 : fives.last!.cost)
                let current = plan.r5 == nil ? 0 : fives.last!.cost
                let before = sum - current
                let scale = before > 0 ? max(0, target - current) / before : 0
                for i in inside where !(plan.r5 != nil && i == fives.count - 1) { fives[i].cost *= scale }
                weeks[w].cost = target
            } else {
                let cap = weeks[w].full * random.next(0.55, 0.96)
                if sum > cap { for i in inside { fives[i].cost *= cap / sum } }
                weeks[w].cost = min(sum, cap)
            }
        }

        var records: [UsageHistory.Record] = []
        var t = from
        while t <= now {
            func spent(_ win: Win, _ now: Date) -> Double {
                let span = win.end > now ? now.timeIntervalSince(win.start) : 5 * 3600
                return win.cost * min(1, max(0, t.timeIntervalSince(win.start) / max(span, 60)))
            }
            let five = fives.first { $0.start <= t && t < $0.end }.map { win -> UsageHistory.Window in
                let cost = spent(win, now)
                return UsageHistory.Window(pct: (cost / win.full * 100).rounded(), reset: win.end, requests: Int(cost * 13),
                                           tokens: Int(cost * 400_000), cost: (cost * 100).rounded() / 100)
            }
            let week = weeks.first { $0.start <= t && t < $0.end }.map { win -> UsageHistory.Window in
                let cost = fives.filter { $0.start >= win.start && $0.start < win.end && $0.start <= t }.reduce(0) { $0 + spent($1, now) }
                return UsageHistory.Window(pct: min(100, (cost / win.full * 100).rounded()), reset: win.end, requests: Int(cost * 13),
                                           tokens: Int(cost * 400_000), cost: (cost * 100).rounded() / 100)
            }
            records.append(UsageHistory.Record(time: t, id: id, fiveHour: five, sevenDay: week))
            t = t.addingTimeInterval(1800)
        }
        let currentFive = plan.r5 == nil ? 0 : fives.last!.cost
        return (records, (currentFive * 100).rounded() / 100, (weeks.last!.cost * 100).rounded() / 100)
    }

    /// What the server cost by hour over 90 days: quiet at night, busiest in the evening.
    private static func hourly(_ now: Date, random: inout Random) -> [Date: Double] {
        let calendar = Calendar.current
        guard var hour = calendar.dateInterval(of: .hour, for: now.addingTimeInterval(-90 * 86400))?.start else { return [:] }
        var out: [Date: Double] = [:]
        while hour <= now {
            let h = calendar.component(.hour, from: hour)
            let shape = [0.5, 0.3, 0.15, 0.08, 0.05, 0.05, 0.1, 0.3, 0.8, 1.6, 2.4, 2.8, 2.5, 2.7, 3.1, 3.3, 3.2, 3.0, 2.9, 3.4, 3.9, 4.2, 3.4, 1.6][h]
            let weekday = calendar.component(.weekday, from: hour)
            let weekend = weekday == 1 || weekday == 7 ? 0.7 : 1
            out[hour] = shape * weekend * random.next(0.5, 1.5)
            hour = hour.addingTimeInterval(3600)
        }
        return out
    }

    // MARK: Checks

    private static func checks(_ now: Date, random: inout Random) {
        var history: [CheckRecord] = []
        var prints: [FingerprintRecord] = []
        var keys: [CheckKey] = []
        func check(_ account: String, _ label: String, _ at: Date, mark: String? = "正常") -> CheckRecord {
            CheckRecord(label: label, account: account, ok: true, status: 200, error: nil, model: "gpt-5.1-codex", effort: "low",
                        first_token: random.next(1.1, 1.7), total: random.next(2.6, 3.3), reply: reply, time: API.iso(at), mark: mark,
                        timezone: "Asia/Tokyo", exit_ip: "103.152.\(Int(random.next(10, 250))).\(Int(random.next(2, 250)))", exit_place: "日本 东京")
        }
        func fingerprint(_ account: String, _ at: Date, _ p: Double) -> FingerprintRecord {
            FingerprintRecord(time: API.iso(at), account: account, label: nil, model: "gpt-5.1-codex", prediction: "gpt-5.1-codex", probability: p,
                              match: true, candidates: [FingerprintCandidate(name: "gpt-5.1-codex", probability: p),
                                                        FingerprintCandidate(name: "gpt-5.1", probability: (1 - p) * 0.55),
                                                        FingerprintCandidate(name: "gpt-5-codex", probability: (1 - p) * 0.3),
                                                        FingerprintCandidate(name: "gpt-5.1-codex-mini", probability: (1 - p) * 0.15)],
                              error: nil, total: random.next(140, 210), warning: nil)
        }
        for (index, plan) in plans.enumerated() {
            let label = ServerAccount(id: 0, name: plan.name, platform: "", type: "", status: "", schedulable: true, error: "", groupIDs: []).label
            keys.append(CheckKey(index: index, name: plan.name, label: label))
            // The newest a couple of hours ago, the rest spread back over the week.
            let step = 7 * 86400 / Double(plan.checks + 1)
            for n in (0..<plan.checks).reversed() {
                history.append(check(plan.name, label, now.addingTimeInterval(-7200 - Double(n) * step - random.next(0, step * 0.5))))
            }
            for n in (0..<plan.prints).reversed() {
                prints.append(fingerprint(plan.name, now.addingTimeInterval(-Double(n) * 3.6 * 86400 - 15 * 3600), [0.96, 0.93, 0.97][n % 3]))
            }
        }
        // Gone from the server: their records stay.
        let gone: [(String, Date?, Double, String?)] = [
            ("kathleenmor22@gmail.com", now.addingTimeInterval(-2 * 86400), 2.2, "正常"),
            ("ruthpendleton9@gmail.com", now.addingTimeInterval(-7 * 86400), 7.1, "正常"),
            ("doriswalt.eu@outlook.com", now.addingTimeInterval(-12 * 86400), 12.3, "异常"),
            ("felixtrenor81@gmail.com", nil, 20, "正常"),
        ]
        for (name, _, last, mark) in gone {
            for n in (1..<4).reversed() { history.append(check(name, name, now.addingTimeInterval(-(last + Double(n) * 1.4) * 86400))) }
            history.append(check(name, name, now.addingTimeInterval(-last * 86400), mark: mark))
        }
        prints.append(fingerprint("kathleenmor22@gmail.com", now.addingTimeInterval(-3 * 86400), 0.95))
        history.sort { $0.time < $1.time }
        prints.sort { $0.time < $1.time }
        CheckStore.shared.demo(keys: keys, history: history, fingerprints: prints)
        RemovedAccounts.shared.demo(Dictionary(uniqueKeysWithValues: gone.map { ($0.0, $0.1) }))
    }

    /// The same numbers every launch.
    private struct Random {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next(_ low: Double, _ high: Double) -> Double {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            z ^= z >> 31
            return low + (high - low) * Double(z >> 11) / Double(1 << 53)
        }
    }
}
#endif
