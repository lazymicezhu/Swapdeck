import Foundation
import Observation

/// Every server account's quota windows and spend after each refresh, one JSON line per account and reading, in
/// QieHao/server-usage-history.jsonl — sub2api keeps only the latest percent, so how much a window holds can only
/// be worked out from a history kept here. A reading the same as that account's last one is not written again.
@Observable @MainActor
final class UsageHistory {
    static let shared = UsageHistory()
    static let fileName = "server-usage-history.jsonl"

    struct Window: Codable, Equatable {
        var pct: Double
        var reset: Date?
        var requests: Int
        var tokens: Int
        var cost: Double

        /// The same reading: sub2api works the reset out afresh each time, so it moves by a second or two.
        static func alike(_ a: Window?, _ b: Window?) -> Bool {
            guard let a, let b else { return a == nil && b == nil }
            let resetAlike = switch (a.reset, b.reset) {
            case let (x?, y?): abs(x.timeIntervalSince(y)) < 60
            case (nil, nil): true
            default: false
            }
            return resetAlike && a.pct == b.pct && a.requests == b.requests && a.tokens == b.tokens && a.cost == b.cost
        }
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
            name == other.name && plan == other.plan && status == other.status && Window.alike(fiveHour, other.fiveHour)
                && Window.alike(sevenDay, other.sevenDay) && todayRequests == other.todayRequests && todayCost == other.todayCost
        }
    }

    /// What the server's recorder (server/recorder) answers: its readings since the cursor, and how it is doing.
    struct RemoteReply: Decodable {
        var records: [Record]
        var polledAt: Date?
        var failures: Int
        var error: String?
    }

    /// Each account's readings of the last 5 weeks, oldest first, for its page. Empty until the file is read.
    private(set) var byAccount: [Int: [Record]] = [:]
    @ObservationIgnored private var last: [Int: Record] = [:]
    /// The file has been read (in the background, at launch). Until then new readings wait in `waiting`, so a
    /// repeat isn't written again for want of the account's last reading.
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var waiting: [() -> Void] = []
    /// The server's recorder read the accounts in the last 3 minutes: the readings are its to write, not this Mac's.
    @ObservationIgnored var remoteFresh = false
    private static let cursorKey = "usageHistory.remoteCursor"
    nonisolated private static let kept: TimeInterval = 35 * 86400
    /// Only this much of the end of the file is read at launch: more than 5 weeks of readings.
    nonisolated private static let tail = 16 << 20
    private static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; return e
    }()

    private init() {
        let url = self.url
        Task { [weak self] in
            let file = await Task.detached(priority: .userInitiated) { Self.read(url) }.value
            self?.apply(file)
        }
    }

    private var url: URL { Disk.url(Self.fileName) }

    func records(for id: Int) -> [Record] { byAccount[id] ?? [] }

    private struct Loaded: Sendable {
        var last: [Int: Record] = [:]
        var byAccount: [Int: [Record]] = [:]
    }

    /// The readings of the last 5 weeks already in the file, and each account's last one, so a restart does not
    /// write them all again. Up to 16 MB, so off the main thread.
    nonisolated private static func read(_ url: URL) -> Loaded {
        var loaded = Loaded()
        guard let handle = try? FileHandle(forReadingFrom: url) else { return loaded }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let from = size > UInt64(tail) ? size - UInt64(tail) : 0
        try? handle.seek(toOffset: from)
        guard let data = try? handle.readToEnd() else { return loaded }
        var lines = data.split(separator: UInt8(ascii: "\n"))
        if from > 0, !lines.isEmpty { lines.removeFirst() }
        let since = Date().addingTimeInterval(-kept)
        for line in lines {
            guard let record = try? JSONDecoder.iso.decode(Record.self, from: Data(line)) else { continue }
            loaded.last[record.id] = record
            if record.time > since { loaded.byAccount[record.id, default: []].append(record) }
        }
        return loaded
    }

    /// Publishes what was read (the pages redraw with it), then does what waited for it.
    private func apply(_ file: Loaded) {
        guard !loaded else { return }
        loaded = true
        last = file.last
        byAccount = file.byAccount
        let queued = waiting
        waiting = []
        queued.forEach { $0() }
    }

    /// Writes the accounts whose windows were read and changed since their last reading — unless the server's
    /// recorder is writing them.
    func record(_ accounts: [ServerAccount]) {
        guard loaded else { waiting.append { [weak self] in self?.record(accounts) }; return }
        guard !remoteFresh else { return }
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
            byAccount[account.id, default: []].append(record)
        }
        append(lines)
    }

    /// Where the recorder's readings were last read up to. The first time, the end of this Mac's own: the
    /// recorder started out from a copy of this file, so only what came after it is new.
    var remoteCursor: Date {
        if let cursor = UserDefaults.standard.object(forKey: Self.cursorKey) as? Date { return cursor }
        // Only before the first reply: the cursor comes from the file, so read it now if that hasn't finished.
        if !loaded { apply(Self.read(url)) }
        return last.values.map(\.time).max() ?? Date().addingTimeInterval(-Self.kept)
    }

    /// The recorder's readings into the file and the pages, the cursor moved on to the newest.
    func merge(_ reply: RemoteReply) {
        remoteFresh = reply.polledAt.map { Date().timeIntervalSince($0) < 180 } ?? false
        guard loaded else {
            waiting.append { [weak self] in
                // A second reply may have waited too, asked for with the same cursor: only what the first didn't bring.
                var reply = reply
                if let cursor = UserDefaults.standard.object(forKey: Self.cursorKey) as? Date { reply.records.removeAll { $0.time <= cursor } }
                self?.merge(reply)
            }
            return
        }
        let since = Date().addingTimeInterval(-Self.kept)
        // Readings that have aged past 5 weeks since launch go, for every account (each list is oldest first).
        for (id, records) in byAccount where (records.first?.time ?? .distantFuture) <= since {
            let kept = records.filter { $0.time > since }
            byAccount[id] = kept.isEmpty ? nil : kept
        }
        guard let newest = reply.records.map(\.time).max() else { return }
        var lines = Data()
        var added: [Int: [Record]] = [:]
        for record in reply.records.sorted(by: { $0.time < $1.time }) {
            guard let line = try? Self.encoder.encode(record) else { continue }
            lines.append(line); lines.append(UInt8(ascii: "\n"))
            if (last[record.id]?.time ?? .distantPast) <= record.time { last[record.id] = record }
            if record.time > since { added[record.id, default: []].append(record) }
        }
        for (id, records) in added {
            // Readings this Mac took while the recorder was out of reach may lie in between: kept in time order.
            byAccount[id] = ((byAccount[id] ?? []) + records).sorted { $0.time < $1.time }
        }
        append(lines)
        UserDefaults.standard.set(newest, forKey: Self.cursorKey)
    }

    /// Adds the lines at the end, after a newline if the file doesn't end with one (a write cut off by a crash),
    /// so the first new reading isn't glued to a half line and lost.
    private func append(_ lines: Data) {
        guard !lines.isEmpty else { return }
        do {
            guard FileManager.default.fileExists(atPath: url.path) else { try lines.write(to: url); return }
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            let end = try handle.seekToEnd()
            var out = lines
            if end > 0 {
                try handle.seek(toOffset: end - 1)
                if try handle.read(upToCount: 1) != Data([UInt8(ascii: "\n")]) { out.insert(UInt8(ascii: "\n"), at: 0) }
                try handle.seekToEnd()
            }
            try handle.write(contentsOf: out)
        } catch {
            NSLog("Swapdeck: could not append to %@: %@", url.path, String(describing: error))
        }
    }

    private static func window(_ w: ServerWindow) -> Window {
        Window(pct: w.utilization, reset: w.resetsAt, requests: w.requests, tokens: w.tokens, cost: w.cost)
    }
}
