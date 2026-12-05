import Foundation

/// Every server account's quota windows and spend after each refresh, one JSON line per account and reading, in
/// QieHao/server-usage-history.jsonl — sub2api keeps only the latest percent, so how much a window holds can only
/// be worked out from a history kept here. A reading the same as that account's last one is not written again.
@MainActor
final class UsageHistory {
    static let shared = UsageHistory()
    static let fileName = "server-usage-history.jsonl"

    struct Window: Codable, Equatable {
        var pct: Double
        var reset: Date?
        var requests: Int
        var tokens: Int
        var cost: Double
    }

    struct Record: Codable {
        var time: Date
        var id: Int
        var name: String
        var email: String?
        var plan: String?
        var status: String
        var fiveHour: Window?
        var sevenDay: Window?
        var todayRequests: Int?
        var todayCost: Double?

        /// Everything but the time, to tell a new reading from a repeat.
        func same(as other: Record) -> Bool {
            name == other.name && plan == other.plan && status == other.status && fiveHour == other.fiveHour
                && sevenDay == other.sevenDay && todayRequests == other.todayRequests && todayCost == other.todayCost
        }
    }

    private var last: [Int: Record] = [:]
    private var loaded = false
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return e
    }()

    private init() {}

    private var url: URL { Disk.url(Self.fileName) }

    /// The last reading of each account already in the file, so a restart does not write them all again.
    private func load() {
        loaded = true
        guard let data = try? Data(contentsOf: url) else { return }
        for line in data.split(separator: UInt8(ascii: "\n")) {
            if let record = try? JSONDecoder.iso.decode(Record.self, from: Data(line)) { last[record.id] = record }
        }
    }

    /// Writes the accounts whose windows were read and changed since their last reading.
    func record(_ accounts: [ServerAccount]) {
        if !loaded { load() }
        let now = Date()
        var lines = Data()
        for account in accounts where account.fiveHour != nil || account.sevenDay != nil {
            let record = Record(time: now, id: account.id, name: account.name, email: account.email, plan: account.planType,
                                status: account.status, fiveHour: account.fiveHour.map(Self.window),
                                sevenDay: account.sevenDay.map(Self.window),
                                todayRequests: account.todayRequests, todayCost: account.todayCost)
            if let previous = last[account.id], previous.same(as: record) { continue }
            guard let line = try? Self.encoder.encode(record) else { continue }
            lines.append(line); lines.append(UInt8(ascii: "\n"))
            last[account.id] = record
        }
        guard !lines.isEmpty else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: lines)
        } else {
            try? lines.write(to: url)
        }
    }

    private static func window(_ w: ServerWindow) -> Window {
        Window(pct: w.utilization, reset: w.resetsAt, requests: w.requests, tokens: w.tokens, cost: w.cost)
    }
}
