import AppKit
import Foundation
import Observation

/// Ciallo and fingerprint checks of the relay's upstream accounts. The checking itself is done by ciallo.py and
/// fingerprint.py, unchanged from the Ciallo desktop app this came from: they send the requests, judge the replies
/// and keep the history, marks and keys in their own folder. That folder is on the server now (server/checks), so
/// checks go on with this Mac shut and the phone sees the same records; this store asks the service there to run
/// them and follows what they say.
///
/// The folder here holds only what the CLI checks (CLIChecks.swift) still run on this Mac, beside their own records.
@MainActor
enum CheckFiles {
    nonisolated static let dir = Disk.base.appendingPathComponent("Ciallo", isDirectory: true)
    nonisolated static var venvPython: String { dir.appendingPathComponent(".venv/bin/python").path }
    nonisolated static var cliFingerprintScript: String { dir.appendingPathComponent("cli_fingerprint.py").path }
    private static let scripts = ["ciallo.py", "fingerprint.py", "cli_fingerprint.py", "setup_fingerprint.sh"]

    /// The scripts become the ones built into the app.
    static func prepare() {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let bundled = Bundle.main.resourceURL?.appendingPathComponent("ciallo") else { return }
        for name in scripts {
            let from = bundled.appendingPathComponent(name), to = dir.appendingPathComponent(name)
            guard let data = try? Data(contentsOf: from), data != (try? Data(contentsOf: to)) else { continue }
            try? data.write(to: to, options: .atomic)
        }
    }

    /// Builds the fingerprint scripts' own Python environment (.venv beside them) with setup_fingerprint.sh.
    /// Returns the last line it printed when that did not work.
    nonisolated static func installEnv() async -> String? {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [dir.appendingPathComponent("setup_fingerprint.sh").path]
            let out = Pipe()
            p.standardOutput = out; p.standardError = out
            do { try p.run() } catch { return error.localizedDescription }
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            if FileManager.default.fileExists(atPath: venvPython) { return nil }
            return text.split(separator: "\n").last.map(String.init) ?? "未知错误"
        }.value
    }
}

// MARK: What the scripts write

/// One Ciallo check, as history.jsonl has it.
struct CheckRecord: Decodable, Identifiable, Hashable {
    let label: String
    let account: String
    let ok: Bool
    let status: Int?
    let error: String?
    let model: String?
    let effort: String?
    let first_token: Double?
    let total: Double?
    let reply: String?
    let time: String
    var mark: String?
    /// The time zone the request claimed, and the exit it was matched to (older records have none).
    let timezone: String?
    let exit_ip: String?
    let exit_place: String?

    var id: String { "\(time)|\(account)" }
    /// "Pacific/Honolulu · 72.253.104.90（艾亚, 夏威夷州, 美国）", for a tooltip.
    var exitText: String? {
        guard let timezone else { return nil }
        guard let exit_ip else { return "\(timezone)（快照默认）" }
        return "\(timezone) · \(exit_ip)" + (exit_place.map { "（\($0)）" } ?? "")
    }
    var date: Date? { AdminStore.date(time) }
    /// The one-account group ran out of quota: says nothing about the account. Told by sub2api's own words, not the
    /// status: the upstream's 503 (server_is_overloaded) is the account itself being turned away.
    var quota: Bool {
        guard !ok, let error = error?.lowercased() else { return false }
        return error.contains("service temporarily unavailable") || error.contains("no available accounts")
    }

    enum Verdict { case normal, abnormal, unmarked, quota, failed }
    var verdict: Verdict {
        if !ok { return quota ? .quota : .failed }
        return mark == "正常" ? .normal : mark == "异常" ? .abnormal : .unmarked
    }
}

struct FingerprintCandidate: Decodable, Hashable {
    let name: String
    let probability: Double?
}

/// One fingerprint check, as fingerprint.jsonl has it.
struct FingerprintRecord: Decodable, Identifiable, Hashable {
    let time: String
    let account: String
    let label: String?
    let model: String?
    let prediction: String?
    let probability: Double?
    let match: Bool?
    let candidates: [FingerprintCandidate]?
    let error: String?
    let total: Double?
    let warning: String?

    var id: String { "fp|\(time)|\(account)" }
    var date: Date? { AdminStore.date(time) }
}

/// An account with a key in ciallo.config.json; `index` is what the scripts are told to check.
struct CheckKey: Decodable, Identifiable, Hashable {
    let index: Int
    let name: String
    let label: String
    var id: String { name }
}

private struct CheckBundle: Decodable {
    let model: String
    let effort: String
    let fingerprint_model: String
    let configured_accounts: [CheckKey]
    let history: [CheckRecord]
    let fingerprints: [FingerprintRecord]
    /// The service's own: its fingerprint environment, and the checks under way there (also those started elsewhere).
    let fingerprint_ready: Bool?
    let fingerprint_installing: Bool?
    let fingerprint_setup_error: String?
    let jobs: [CheckJob]?
}

private struct CheckJob: Decodable {
    let id: String
    let kind: String
    let names: [String]
    let done: Bool
}

/// What one of ciallo.py's own commands printed, run there.
private struct ScriptReply: Decodable {
    let out: String
    let err: String
    let status: Int
}

private struct KeyEntry: Codable {
    var label: String
    var name: String
    var api_key: String
}

private struct KeyFile: Decodable { let accounts: [KeyEntry] }

/// A check in progress, or the one just finished, for one account.
struct CheckLive: Hashable {
    enum Phase: Hashable { case idle, locating, queued, connecting, waiting, thinking, replying }
    struct Round: Hashable { var count = 0; var expected = 300; var done = false; var failed = false }

    var phase = Phase.idle
    var reply = ""
    var firstToken: Double?
    var error: String?
    var fingerprinting = false
    var rounds = [Round(), Round(), Round()]
    var fingerprintError: String?
    /// The check last started here was the fingerprint (nil: none this session, go by the records' times).
    var lastFingerprint: Bool?

    var running: Bool { phase != .idle }
    var phaseText: String {
        switch phase {
        case .idle: return ""
        case .locating: return "查出口时区"
        case .queued: return "排队中"
        case .connecting: return "连接中"
        case .waiting: return "等待响应"
        case .thinking: return "思考中"
        case .replying: return "回复中"
        }
    }
}

enum CheckKind: String { case ciallo, fingerprint }

@Observable @MainActor
final class CheckStore {
    static let shared = CheckStore()

    private(set) var keys: [CheckKey] = []
    private(set) var history: [CheckRecord] = []
    private(set) var fingerprints: [FingerprintRecord] = []
    private(set) var model = "gpt-6.2-sol"
    private(set) var effort = "medium"
    private(set) var fingerprintModel = "gpt-6.2-sol"
    private(set) var loaded = false

    /// By account name.
    private(set) var live: [String: CheckLive] = [:]
    private(set) var latest: [String: CheckRecord] = [:]
    private(set) var latestFingerprint: [String: FingerprintRecord] = [:]
    /// By account name, worked out when the records change rather than each time a list draws: the newest check or
    /// fingerprint, and the name the records last gave it (fingerprints only where no check gives one).
    private(set) var lastSeen: [String: Date] = [:]
    private(set) var recordedLabels: [String: String] = [:]
    /// The records again by account name, oldest first, so one account's page does not sift all of them; and the
    /// ids already here, so a result that comes again is not taken twice.
    private var checksByAccount: [String: [CheckRecord]] = [:]
    private var printsByAccount: [String: [FingerprintRecord]] = [:]
    /// Every account name with a check or fingerprint here.
    private(set) var recordedNames: Set<String> = []
    @ObservationIgnored private var checkIDs: Set<String> = []
    @ObservationIgnored private var printIDs: Set<String> = []
    /// Accounts whose key is being opened on the server, by id; and by name those of a check under way still
    /// waiting for theirs, behind the ones ahead of them.
    private(set) var preparing: Set<Int> = []
    private(set) var waiting: Set<String> = []
    private(set) var fingerprintStatus: String?
    /// The server's fingerprint environment is there, or being put there.
    private(set) var hasFingerprintEnv = false
    private(set) var installing = false
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?

    /// A check under way on the server that this Mac follows.
    private struct Run {
        let kind: CheckKind
        let names: [String]
        /// What the scripts call each account, from their `start`.
        var byIndex: [Int: String] = [:]
        /// Events taken so far: where a stream that dropped picks up again.
        var received = 0
        var fatal: String?
    }
    private var runs: [String: Run] = [:]
    /// Checks whose end was seen here, so a reload that lists them a moment longer does not follow them again.
    private var ended: Set<String> = []
    private var stopping = false
    /// The server's id of each account a check was asked for, to tell which one's key is being opened.
    private var ids: [String: Int] = [:]
    /// Accounts of a check asked for whose job the server has not named yet: not to be asked for again meanwhile.
    private var starting: Set<String> = []

    var busy: Bool { !runs.isEmpty || !preparing.isEmpty || !waiting.isEmpty || !starting.isEmpty }

    func say(_ text: String?) {
        message = text
        messageTask?.cancel()
        messageTask = MessageExpiry.schedule(text) { [weak self] in self?.message = nil }
    }

    func hasKey(_ name: String) -> Bool { keys.contains { $0.name == name } }
    func records(for name: String) -> [CheckRecord] { checksByAccount[name] ?? [] }
    func fingerprints(for name: String) -> [FingerprintRecord] { printsByAccount[name] ?? [] }

    // MARK: Loading

    /// Reads the records, keys and checks under way from the check service.
    func load() async {
        switch await AdminStore.shared.checks("data") {
        case .failure(let failure):
            // Not signed in yet: the first refresh after signing in reads them.
            if failure.status != 401 || AdminStore.shared.signedIn { say("读取检测数据失败：\(failure.message)") }
        case .success(let data):
            guard let bundle = try? JSONDecoder().decode(CheckBundle.self, from: data) else { say("检测数据无法解析"); return }
            apply(bundle)
        }
    }

    private func apply(_ bundle: CheckBundle) {
        loaded = true
        keys = bundle.configured_accounts
        history = bundle.history
        fingerprints = bundle.fingerprints
        model = bundle.model; effort = bundle.effort; fingerprintModel = bundle.fingerprint_model
        hasFingerprintEnv = bundle.fingerprint_ready ?? false
        installing = bundle.fingerprint_installing ?? false
        // The newest check, failed or not: a failure shows on the card rather than the last good reply.
        var newest: [String: CheckRecord] = [:]
        for record in bundle.history { newest[record.account] = record }
        latest = newest
        latestFingerprint = Dictionary(bundle.fingerprints.map { ($0.account, $0) }, uniquingKeysWith: { _, new in new })
        reindex()
        RemovedAccounts.shared.update()
        // Checks started from the phone, or before this app opened, show here as they go.
        for job in bundle.jobs ?? [] where !job.done && runs[job.id] == nil && !ended.contains(job.id) {
            guard let kind = CheckKind(rawValue: job.kind) else { continue }
            prime(kind, job.names)
            follow(job.id, kind: kind, names: job.names)
        }
    }

    private func reindex() {
        var seen: [String: Date] = [:], labels: [String: String] = [:]
        var checks: [String: [CheckRecord]] = [:], prints: [String: [FingerprintRecord]] = [:]
        for record in history {
            labels[record.account] = record.label
            checks[record.account, default: []].append(record)
            if let date = record.date, date > seen[record.account] ?? .distantPast { seen[record.account] = date }
        }
        for print in fingerprints {
            if let label = print.label, labels[print.account] == nil { labels[print.account] = label }
            prints[print.account, default: []].append(print)
            if let date = print.date, date > seen[print.account] ?? .distantPast { seen[print.account] = date }
        }
        lastSeen = seen; recordedLabels = labels
        checksByAccount = checks; printsByAccount = prints
        recordedNames = Set(checks.keys).union(prints.keys)
        checkIDs = Set(history.map(\.id)); printIDs = Set(fingerprints.map(\.id))
    }

    /// One record more, from a check under way: the indexes take it without going over the rest again.
    private func add(_ record: CheckRecord) {
        guard checkIDs.insert(record.id).inserted else { return }
        history.append(record)
        checksByAccount[record.account, default: []].append(record)
        if !recordedNames.contains(record.account) { recordedNames.insert(record.account) }
        recordedLabels[record.account] = record.label
        if let date = record.date, date > lastSeen[record.account] ?? .distantPast { lastSeen[record.account] = date }
    }

    private func add(_ print: FingerprintRecord) {
        guard printIDs.insert(print.id).inserted else { return }
        fingerprints.append(print)
        printsByAccount[print.account, default: []].append(print)
        if !recordedNames.contains(print.account) { recordedNames.insert(print.account) }
        if let label = print.label, recordedLabels[print.account] == nil { recordedLabels[print.account] = label }
        if let date = print.date, date > lastSeen[print.account] ?? .distantPast { lastSeen[print.account] = date }
    }

    // MARK: Checking

    /// Checks these accounts on the server, all in one go. Those without a key get theirs opened there first, one
    /// after another, in this admin's name; the key is filed under the account's name on the relay, so earlier
    /// history under that name carries on. Accounts already being checked are left to it.
    func start(_ kind: CheckKind, _ accounts: [SiteAccount]) async {
        if kind == .fingerprint, !hasFingerprintEnv { say("服务器上还没有装好指纹检测环境，在「账号」右边的菜单里安装。"); return }
        let taken = Set(runs.values.flatMap(\.names)).union(waiting).union(starting)
        let targets = accounts.filter { !taken.contains($0.name) }
        guard !targets.isEmpty else { return }
        for account in targets { if let id = account.server?.id { ids[account.name] = id } }
        let names = targets.map(\.name)
        prime(kind, names)
        // Held until the server names the job: a second press meanwhile would otherwise ask for them again.
        starting.formUnion(names)
        let body: [String: Any] = ["kind": kind.rawValue, "accounts": targets.map { account -> [String: Any] in
            var item: [String: Any] = ["name": account.name]
            if let id = account.server?.id { item["id"] = id }
            return item
        }]
        let reply = await AdminStore.shared.checks("run", body: body)
        starting.subtract(names)
        guard case .success(let data) = reply,
              let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["job"] as? String else {
            if case .failure(let failure) = reply { say("没能开始检测：\(failure.message)") } else { say("检测服务的回应无法解析") }
            settle(kind, names, error: nil)
            return
        }
        follow(id, kind: kind, names: names)
    }

    /// Shows the accounts as being checked: those with a key at once, the others as waiting for theirs.
    private func prime(_ kind: CheckKind, _ names: [String]) {
        for name in names {
            if hasKey(name) { begin(kind, name) } else { waiting.insert(name) }
        }
        if kind == .fingerprint { fingerprintStatus = "正在准备指纹参考库…" }
    }

    private func begin(_ kind: CheckKind, _ name: String) {
        var state = live[name] ?? CheckLive()
        switch kind {
        case .ciallo:
            state.phase = .locating; state.reply = ""; state.firstToken = nil; state.error = nil; state.lastFingerprint = false
        case .fingerprint:
            state.fingerprinting = true; state.rounds = [.init(), .init(), .init()]; state.fingerprintError = nil; state.lastFingerprint = true
        }
        live[name] = state
    }

    /// Ends what is left of these accounts' check, with the error to show unless it was stopped on purpose.
    private func settle(_ kind: CheckKind, _ names: [String], error: String?) {
        for name in names {
            var unstarted = waiting.remove(name) != nil
            if let id = ids[name], preparing.remove(id) != nil { unstarted = true }
            switch kind {
            case .ciallo:
                guard unstarted || live[name]?.running == true else { continue }
                var state = live[name] ?? CheckLive()
                state.phase = .idle
                if let error { state.error = error }
                live[name] = state
            case .fingerprint:
                guard unstarted || live[name]?.fingerprinting == true else { continue }
                var state = live[name] ?? CheckLive()
                state.fingerprinting = false
                if let error { state.fingerprintError = error }
                live[name] = state
            }
        }
        if !runs.values.contains(where: { $0.kind == .fingerprint }) { fingerprintStatus = nil }
    }

    /// Ends every check now running. What an account had already answered is kept; the rest is left as it was.
    func stop() {
        guard !runs.isEmpty else { return }
        stopping = true
        Task {
            if case .failure(let failure) = await AdminStore.shared.checks("stop", body: [String: Any]()) {
                // Nothing was stopped: what comes from the checks still shows.
                stopping = false
                say("停止失败：\(failure.message)")
            }
        }
    }

    // MARK: Following a check

    private func follow(_ id: String, kind: CheckKind, names: [String]) {
        // A reload while the check was being asked for may have found it on the server and followed it already.
        guard runs[id] == nil, !ended.contains(id) else { return }
        runs[id] = Run(kind: kind, names: names)
        Task { await read(id) }
    }

    /// Takes the check's events as they come, picking up where it left off when the stream drops, until its end.
    private func read(_ id: String) async {
        var failures = 0
        var refused: String?  // the token the stream last turned away, to have it renewed
        while let run = runs[id] {
            guard let token = await AdminStore.shared.token(replacing: refused) else {
                lose(id, "登录已失效，看不到这次检测的进度了。"); return
            }
            refused = nil
            let inbox = Inbox()
            let from = run.received
            let status: Int
            do {
                status = try await Task.detached(priority: .userInitiated) {
                    let (lines, status) = try await Sub2API.checkEvents(job: id, from: from, token: token)
                    guard status == 200 else { return status }
                    for try await line in lines {
                        if inbox.put(line) { Task { @MainActor in self.drain(id, inbox) } }
                    }
                    return status
                }.value
            } catch { status = 0 }
            drain(id, inbox)
            guard runs[id] != nil else { return }  // its end came in
            switch status {
            case 200: failures = 0
            case 401: refused = token; failures += 1
            case 404: lose(id, "服务器上已经找不到这次检测了。"); return
            default: failures += 1
            }
            if failures >= 6 { lose(id, "和服务器上的检测服务断开了，检测可能还在进行，稍后刷新看看。"); return }
            try? await Task.sleep(for: .seconds(failures == 0 ? 0.5 : 2))
        }
    }

    private func drain(_ id: String, _ inbox: Inbox) {
        for line in inbox.take() {
            guard runs[id] != nil else { return }
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            handle(id, event)
        }
    }

    /// Lost track of it: shown as ended here. A reload follows it again if it is still going on the server.
    private func lose(_ id: String, _ text: String) {
        guard let run = runs.removeValue(forKey: id) else { return }
        settle(run.kind, run.names, error: text)
        if runs.isEmpty { stopping = false }
    }

    private func handle(_ id: String, _ event: [String: Any]) {
        guard let run = runs[id] else { return }
        let type = event["type"] as? String ?? ""
        guard type != "ping" else { return }
        runs[id]?.received += 1
        let name = event["name"] as? String ?? ""
        switch type {
        case "note": say(event["message"] as? String)
        case "queued":
            // Another check of the same kind is running on the server; this one waits behind it.
            for name in event["names"] as? [String] ?? [] where live[name]?.running == true { live[name]?.phase = .queued }
        case "preparing":
            waiting.remove(name)
            if let account = ids[name] ?? AdminStore.shared.accounts.first(where: { $0.name == name })?.id {
                ids[name] = account
                preparing.insert(account)
            }
        case "key":
            if let account = ids[name] { preparing.remove(account) }
            waiting.remove(name)
            if !stopping { begin(run.kind, name) }
        case "problem":
            settle(run.kind, [name], error: event["message"] as? String ?? "未知错误")
        case "start":
            let indexes = Set((event["indexes"] as? [Any] ?? []).compactMap(Sub2API.int))
            var byIndex: [Int: String] = [:]
            for item in event["accounts"] as? [[String: Any]] ?? [] {
                if let index = Sub2API.int(item["index"]), indexes.contains(index), let name = item["name"] as? String { byIndex[index] = name }
            }
            runs[id]?.byIndex = byIndex
            if run.kind == .ciallo {
                // Checked one after another: each waits here until its own "begin".
                for name in byIndex.values where live[name]?.phase == .locating { live[name]?.phase = .queued }
            }
        case "fatal": runs[id]?.fatal = event["message"] as? String ?? "未知错误"
        case "exit": finish(id, event)
        default:
            switch run.kind {
            case .ciallo: cialloEvent(event, names: run.byIndex)
            case .fingerprint: fingerprintEvent(event, names: run.byIndex)
            }
        }
    }

    private func finish(_ id: String, _ event: [String: Any]) {
        guard let run = runs.removeValue(forKey: id) else { return }
        ended.insert(id)
        let stopped = stopping || event["stopped"] as? Bool == true
        let stderr = event["stderr"] as? String ?? ""
        let error = run.fatal ?? ((run.kind == .ciallo ? "检测脚本意外退出。" : "指纹检测脚本意外退出。") + stderr)
        settle(run.kind, run.names, error: stopped ? nil : error)
        if runs.isEmpty { stopping = false }
        Task {
            await load()
            // What the check used shows on the server right away, not at the next minute.
            await AdminStore.shared.refresh()
        }
    }

    private func cialloEvent(_ event: [String: Any], names: [Int: String]) {
        guard let index = Sub2API.int(event["index"]), let name = names[index] else { return }
        switch event["type"] as? String ?? "" {
        case "begin": live[name]?.phase = .connecting
        case "connected": live[name]?.phase = .waiting
        case "thinking": if live[name]?.phase != .replying { live[name]?.phase = .thinking }
        case "first_token":
            live[name]?.phase = .replying
            live[name]?.firstToken = event["elapsed"] as? Double
        case "delta":
            live[name]?.phase = .replying
            live[name]?.reply += event["text"] as? String ?? ""
        case "result":
            // The record itself comes with the reload that follows; until then the card shows it from here.
            live[name]?.phase = .idle
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(CheckRecord.self, from: data) {
                // A check followed again from its start says what the records already have: `add` leaves those.
                add(record)
                latest[name] = record
            }
        default: break
        }
    }

    private func fingerprintEvent(_ event: [String: Any], names: [Int: String]) {
        let type = event["type"] as? String ?? ""
        switch type {
        case "status": fingerprintStatus = event["message"] as? String; return
        case "ready": fingerprintStatus = nil; return
        default: break
        }
        guard let index = Sub2API.int(event["index"]), let name = names[index] else { return }
        if type == "sample", let round = event["round"] as? Int, live[name]?.rounds.indices.contains(round) == true {
            var value = live[name]!.rounds[round]
            value.expected = event["expected"] as? Int ?? value.expected
            value.count = event["count"] as? Int ?? value.count
            let state = event["state"] as? String
            value.done = state == "complete" || state == "truncated"
            value.failed = state == "failed"
            // Writing the same value back would still redraw everything that reads `live`.
            if value != live[name]!.rounds[round] { live[name]?.rounds[round] = value }
        } else if type == "result" {
            live[name]?.fingerprinting = false
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(FingerprintRecord.self, from: data) {
                add(record)
                latestFingerprint[name] = record
            }
        }
    }

    /// Runs a script here that prints one JSON event per line, handing each to `handle`. Returns what it wrote to
    /// stderr. The CLI checks still run on this Mac. A stop through `gate` ends it, also one that came before it started.
    func stream(_ process: Process, gate: ProcessGate? = nil, handle: @escaping @MainActor ([String: Any]) -> Void) async -> String {
        await Task.detached(priority: .userInitiated) {
            let out = Pipe(), err = Pipe()
            process.standardOutput = out; process.standardError = err
            if gate?.cancelled == true { return "" }
            do { try process.run() } catch { return "无法启动：\(error.localizedDescription)" }
            gate?.started(process)
            // stderr is read beside stdout: a script that fills its pipe there would otherwise wait for ever while
            // this waits for its stdout to end.
            let errReader = err.fileHandleForReading
            async let errData: Data = withCheckedContinuation { done in
                DispatchQueue.global(qos: .utility).async { done.resume(returning: errReader.readDataToEndOfFile()) }
            }
            let reader = out.fileHandleForReading
            var buffer = Data()
            // Every whole line one read brings goes over in a single hop, so a burst of events is one update here
            // rather than one each.
            func emit(_ lines: [Data]) async {
                guard !lines.isEmpty else { return }
                await MainActor.run {
                    for line in lines {
                        if let event = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { handle(event) }
                    }
                }
            }
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                var lines: [Data] = []
                while let newline = buffer.firstIndex(of: 0x0A) {
                    lines.append(Data(buffer[buffer.startIndex..<newline]))
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
                await emit(lines)
            }
            if !buffer.isEmpty { await emit([buffer]) }
            let text = String(decoding: await errData, as: UTF8.self)
            process.waitUntilExit()
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    // MARK: Marks and keys

    /// One of ciallo.py's own commands, run by the service beside the records.
    private func script(_ args: [String], input: Data? = nil) async -> (out: Data, err: String, status: Int) {
        var body: [String: Any] = ["args": args]
        if let input { body["input"] = String(decoding: input, as: UTF8.self) }
        switch await AdminStore.shared.checks("script", body: body) {
        case .failure(let failure): return (Data(), failure.message, -1)
        case .success(let data):
            guard let reply = try? JSONDecoder().decode(ScriptReply.self, from: data) else { return (Data(), "检测服务的回应无法解析", -1) }
            return (Data(reply.out.utf8), reply.err, reply.status)
        }
    }

    /// 正常 or 异常 by hand, or nil to clear.
    func mark(_ record: CheckRecord, _ value: String?) {
        for i in history.indices where history[i].id == record.id { history[i].mark = value }
        if let list = checksByAccount[record.account] {
            for i in list.indices where list[i].id == record.id { checksByAccount[record.account]?[i].mark = value }
        }
        if latest[record.account]?.id == record.id { latest[record.account]?.mark = value }
        Task {
            let done = await script(["--mark", record.time, record.account, value ?? "清除"])
            if done.status != 0 { say("标记没有保存：\(done.err)") }
        }
    }

    /// Rewrites the key list through ciallo.py, which keeps the rest of its settings.
    private func editKeys(_ change: (inout [KeyEntry]) -> Void) async -> String? {
        let read = await script(["--accounts-json"])
        guard var entries = (try? JSONDecoder().decode(KeyFile.self, from: read.out))?.accounts else { return "读取 Key 配置失败：\(read.err)" }
        change(&entries)
        guard let body = try? JSONEncoder().encode(entries) else { return "Key 配置无法编码" }
        let saved = await script(["--save-accounts"], input: body)
        return saved.status == 0 ? nil : "保存 Key 配置失败：\(saved.err)"
    }

    /// Keys whose name the server does not list and that turned out not to be a renamed account's: not asked about again.
    private var strangers: Set<String> = []

    /// An account renamed on the server would leave its key, history and marks behind under the old name, as a
    /// second row. The key on the server still says which account it was opened for, so they follow the new name.
    func follow(_ accounts: [ServerAccount]) async {
        guard loaded, !busy, !accounts.isEmpty else { return }
        let names = Set(accounts.map(\.name))
        let orphans = Set(keys.map(\.name)).subtracting(names).subtracting(strangers)
        guard !orphans.isEmpty else { return }
        let read = await script(["--accounts-json"])
        guard let entries = (try? JSONDecoder().decode(KeyFile.self, from: read.out))?.accounts else { return }
        let owners = await AdminStore.shared.checkKeyOwners()
        let byID = Dictionary(accounts.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var renames: [String: [String: String]] = [:]
        // A key carried over from the Ciallo app was not opened by this one, so the server cannot say whose it is:
        // then the mailbox in the old name ("GPT(日区)-x@y" → "x@y") has to belong to exactly one account.
        func byMail(_ old: String) -> ServerAccount? {
            let tail = old.split(separator: "-", maxSplits: 1).last.map(String.init) ?? old
            let mail = (tail.contains("@") ? tail : old).lowercased()
            guard mail.contains("@") else { return nil }
            let found = accounts.filter { $0.name.lowercased() == mail || $0.name.lowercased().hasSuffix("-" + mail) || $0.email?.lowercased() == mail }
            return found.count == 1 ? found[0] : nil
        }
        for entry in entries where orphans.contains(entry.name) {
            if let account = owners[entry.api_key].flatMap({ byID[$0] }) ?? byMail(entry.name) {
                renames[entry.name] = ["name": account.name, "label": account.label]
            } else { strangers.insert(entry.name) }
        }
        guard !renames.isEmpty, !busy, let body = try? JSONEncoder().encode(renames) else { return }
        let done = await script(["--rename-accounts"], input: body)
        if done.status != 0 { say("跟随服务器改名失败：\(done.err)"); return }
        await load()
        say("服务器上有 \(renames.count) 个账号改了名，检测记录已跟到新名字下")
    }

    /// Forgets the key kept for an account; its history and marks stay.
    func removeKey(_ name: String) async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        if let error = await editKeys({ $0.removeAll { $0.name == name } }) { say(error) }
        await load()
    }

    /// Deletes an account everywhere: from the server (with its check group and key) and its key in the records.
    /// Its history and marks stay, but nothing shows it any more.
    func deleteAccount(_ account: SiteAccount) async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        if let server = account.server, let error = await AdminStore.shared.deleteAccount(server) { say(error); return }
        if account.key != nil, let error = await editKeys({ $0.removeAll { $0.name == account.name } }) { say(error) }
        await load()
        say("已删除 \(account.label)")
    }

    /// Deletes for good what is kept for accounts gone from the server: their keys, history, fingerprints and marks.
    func forget(_ names: [String]) async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        guard let body = try? JSONEncoder().encode(names) else { return }
        let done = await script(["--forget-accounts"], input: body)
        if done.status != 0 { say("删除记录失败：\(done.err)"); return }
        await load()
        say(names.count == 1 ? "已删除这个账号的检测记录" : "已删除 \(names.count) 个账号的检测记录")
    }

    /// Removes the groups and keys opened on the server for checks, and those keys from the records.
    func removeServerKeys() async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        let result = await AdminStore.shared.removeCheckKeys()
        if !result.keys.isEmpty {
            _ = await editKeys { $0.removeAll { result.keys.contains($0.api_key) } }
            await load()
        }
        say(result.failures.isEmpty ? "已清理 \(result.keys.count) 个检测 Key 及其分组" : "部分未清理：" + result.failures.joined(separator: "；"))
        await AdminStore.shared.refresh()
    }

    /// Has the service build the fingerprint check's Python environment on the server, and waits for it.
    func installFingerprintEnv() async {
        guard !installing else { return }
        installing = true
        defer { installing = false }
        say("正在服务器上安装指纹检测环境…")
        if case .failure(let failure) = await AdminStore.shared.checks("setup-fingerprint", method: "POST") {
            say("安装失败：\(failure.message)"); return
        }
        var problem: String?
        for _ in 0..<200 {  // about 10 minutes
            try? await Task.sleep(for: .seconds(3))
            guard case .success(let data) = await AdminStore.shared.checks("data"),
                  let bundle = try? JSONDecoder().decode(CheckBundle.self, from: data) else { continue }
            apply(bundle)
            installing = true
            if bundle.fingerprint_installing != true { problem = bundle.fingerprint_setup_error; break }
        }
        say(hasFingerprintEnv ? "指纹检测环境已就绪" : "安装失败：\(problem ?? "等了 10 分钟还没装好")")
    }

    /// The records as a spreadsheet, made on the server and opened here.
    func exportCSV() async {
        switch await AdminStore.shared.checks("export") {
        case .failure(let failure): say("导出失败：\(failure.message)")
        case .success(let data):
            let url = CheckFiles.dir.appendingPathComponent("history.csv")
            do {
                try FileManager.default.createDirectory(at: CheckFiles.dir, withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            } catch { say("导出失败：\(error.localizedDescription)"); return }
            NSWorkspace.shared.open(url)
            say("已导出并打开 history.csv")
        }
    }
}

/// Lets a stop reach a script run here even before it has started: stopped before, it is not started at all, or
/// ended the moment it has.
final class ProcessGate: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var stopped = false

    var cancelled: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func started(_ process: Process) {
        lock.lock(); defer { lock.unlock() }
        if stopped { process.terminate() } else { self.process = process }
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if let process, process.isRunning { process.terminate() }
    }
}

/// Lines read off the network, handed over to the main actor in batches: all that came while it was busy, so a
/// burst of events is one update rather than one each.
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var queued = false

    /// Keeps the line; true when nothing is queued to take it yet.
    func put(_ line: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        lines.append(line)
        if queued { return false }
        queued = true
        return true
    }

    func take() -> [String] {
        lock.lock(); defer { lock.unlock() }
        queued = false
        defer { lines = [] }
        return lines
    }
}
