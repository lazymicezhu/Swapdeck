import Foundation
import Observation

/// Ciallo and fingerprint checks of the relay's upstream accounts, the same as the Mac app's CheckStore: the
/// checking is done by the check service on the server (server/checks), which keeps the history, marks and keys;
/// this store asks it to run checks and follows what they say.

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
    let timezone: String?
    let exit_ip: String?
    let exit_place: String?

    var id: String { "\(time)|\(account)" }
    var exitText: String? {
        guard let timezone else { return nil }
        guard let exit_ip else { return "\(timezone)（快照默认）" }
        return "\(timezone) · \(exit_ip)" + (exit_place.map { "（\($0)）" } ?? "")
    }
    var date: Date? { API.date(time) }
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
    var date: Date? { API.date(time) }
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
    private(set) var lastSeen: [String: Date] = [:]
    private(set) var recordedLabels: [String: String] = [:]
    /// The records by account, in the order kept, and the keys by name: built when the records change, not on every draw.
    private(set) var recordsByAccount: [String: [CheckRecord]] = [:]
    private(set) var printsByAccount: [String: [FingerprintRecord]] = [:]
    private(set) var keyByName: [String: CheckKey] = [:]
    /// Every name with a key, a check or a fingerprint kept.
    private(set) var knownNames: Set<String> = []
    /// Accounts whose key is being opened on the server, by id; and by name those still waiting for theirs.
    private(set) var preparing: Set<Int> = []
    private(set) var waiting: Set<String> = []
    private(set) var fingerprintStatus: String?
    /// The server's fingerprint environment is there, or being put there.
    private(set) var hasFingerprintEnv = false
    private(set) var installing = false
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?

    private struct Run {
        let kind: CheckKind
        let names: [String]
        var byIndex: [Int: String] = [:]
        var received = 0
        var fatal: String?
    }
    private var runs: [String: Run] = [:]
    /// What follows each check's events, so signing out can stop it.
    private var readers: [String: Task<Void, Never>] = [:]
    private var ended: Set<String> = []
    private var stopping = false
    private var ids: [String: Int] = [:]

    var busy: Bool { !runs.isEmpty || !preparing.isEmpty || !waiting.isEmpty }

    func say(_ text: String?) {
        message = text
        messageTask?.cancel()
        guard text != nil else { return }
        messageTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(6))
            if !Task.isCancelled { self?.message = nil }
        }
    }

    func hasKey(_ name: String) -> Bool { keyByName[name] != nil }
    func records(for name: String) -> [CheckRecord] { recordsByAccount[name] ?? [] }
    func prints(for name: String) -> [FingerprintRecord] { printsByAccount[name] ?? [] }

    /// Signed out: nothing of the last admin's is kept, and nothing still under way for them goes on.
    func clear() {
        for reader in readers.values { reader.cancel() }
        readers = [:]
        installTask?.cancel(); installTask = nil
        messageTask?.cancel(); messageTask = nil
        keys = []; history = []; fingerprints = []; loaded = false
        live = [:]; latest = [:]; latestFingerprint = [:]; lastSeen = [:]; recordedLabels = [:]
        recordsByAccount = [:]; printsByAccount = [:]; keyByName = [:]; knownNames = []
        preparing = []; waiting = []; fingerprintStatus = nil; runs = [:]; ended = []; stopping = false; ids = [:]
        strangers = []; hasFingerprintEnv = false; installing = false
        message = nil
    }

    // MARK: Loading

    func load() async {
        #if targetEnvironment(simulator)
        if AdminStore.demoMode { return }
        #endif
        let admin = AdminStore.shared, session = admin.session
        let result = await admin.checks("data")
        // Signed out (or in again) while it was read: it belongs to no one shown now.
        guard admin.current(session) else { return }
        switch result {
        case .failure(let failure):
            say("读取检测数据失败：\(failure.message)")
        case .success(let data):
            guard let bundle = try? JSONDecoder().decode(CheckBundle.self, from: data) else { say("检测数据无法解析"); return }
            apply(bundle, session: session)
        }
    }

    private func apply(_ bundle: CheckBundle, session: Int) {
        guard AdminStore.shared.current(session) else { return }
        loaded = true
        keys = bundle.configured_accounts
        history = bundle.history
        fingerprints = bundle.fingerprints
        model = bundle.model; effort = bundle.effort; fingerprintModel = bundle.fingerprint_model
        hasFingerprintEnv = bundle.fingerprint_ready ?? false
        installing = bundle.fingerprint_installing ?? false
        var newest: [String: CheckRecord] = [:]
        for record in bundle.history { newest[record.account] = record }
        latest = newest
        latestFingerprint = Dictionary(bundle.fingerprints.map { ($0.account, $0) }, uniquingKeysWith: { _, new in new })
        reindex()
        RemovedAccounts.shared.update()
        // Checks started on the Mac, or before this app opened, show here as they go.
        for job in bundle.jobs ?? [] where !job.done && runs[job.id] == nil && !ended.contains(job.id) {
            guard let kind = CheckKind(rawValue: job.kind) else { continue }
            prime(kind, job.names)
            follow(job.id, kind: kind, names: job.names)
        }
    }

    private func reindex() {
        var seen: [String: Date] = [:], labels: [String: String] = [:]
        var byAccount: [String: [CheckRecord]] = [:], printsBy: [String: [FingerprintRecord]] = [:]
        for record in history {
            labels[record.account] = record.label
            byAccount[record.account, default: []].append(record)
            if let date = record.date, date > seen[record.account] ?? .distantPast { seen[record.account] = date }
        }
        for print in fingerprints {
            if let label = print.label, labels[print.account] == nil { labels[print.account] = label }
            printsBy[print.account, default: []].append(print)
            if let date = print.date, date > seen[print.account] ?? .distantPast { seen[print.account] = date }
        }
        lastSeen = seen; recordedLabels = labels
        recordsByAccount = byAccount; printsByAccount = printsBy
        keyByName = Dictionary(keys.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        knownNames = Set(keyByName.keys).union(byAccount.keys).union(printsBy.keys)
    }

    // MARK: Checking

    /// Checks these accounts on the server, all in one go; those without a key get theirs opened there first.
    func start(_ kind: CheckKind, _ accounts: [SiteAccount]) async {
        if kind == .fingerprint, !hasFingerprintEnv { say("服务器上还没有装好指纹检测环境，在右上角「⋯」里安装。"); return }
        let taken = Set(runs.values.flatMap(\.names)).union(waiting)
        let targets = accounts.filter { !taken.contains($0.name) }
        guard !targets.isEmpty else { return }
        for account in targets { if let id = account.server?.id { ids[account.name] = id } }
        let names = targets.map(\.name)
        prime(kind, names)
        let body: [String: Any] = ["kind": kind.rawValue, "accounts": targets.map { account -> [String: Any] in
            var item: [String: Any] = ["name": account.name]
            if let id = account.server?.id { item["id"] = id }
            return item
        }]
        let session = AdminStore.shared.session
        let reply = await AdminStore.shared.checks("run", body: body)
        guard AdminStore.shared.current(session) else { return }
        guard case .success(let data) = reply,
              let id = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["job"] as? String else {
            if case .failure(let failure) = reply { say("没能开始检测：\(failure.message)") } else { say("检测服务的回应无法解析") }
            settle(kind, names, error: nil)
            return
        }
        follow(id, kind: kind, names: names)
    }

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

    /// Ends every check now running. What an account had already answered is kept.
    func stop() {
        guard !runs.isEmpty else { return }
        stopping = true
        Task {
            if case .failure(let failure) = await AdminStore.shared.checks("stop", body: [String: Any]()) { say("停止失败：\(failure.message)") }
        }
    }

    // MARK: Following a check

    private func follow(_ id: String, kind: CheckKind, names: [String]) {
        runs[id] = Run(kind: kind, names: names)
        let session = AdminStore.shared.session
        readers[id] = Task { await read(id, session: session) }
    }

    /// Takes the check's events as they come, picking up where it left off when the stream drops, until its end —
    /// or until signing out, after which nothing it reads is written.
    private func read(_ id: String, session: Int) async {
        let admin = AdminStore.shared
        defer { if admin.current(session) { readers[id] = nil } }
        var failures = 0, stale: String?
        while let run = runs[id], admin.current(session), !Task.isCancelled {
            guard var token = admin.token else { lose(id, "登录已失效，看不到这次检测的进度了。"); return }
            if let old = stale {
                stale = nil
                switch await admin.renew(after: old) {
                case .renewed(let fresh): token = fresh
                case .rejected: lose(id, "登录已失效，看不到这次检测的进度了。"); return
                case .failed: break
                }
                guard admin.current(session), runs[id] != nil else { return }
            }
            let inbox = Inbox()
            let from = run.received
            let status: Int
            let stream = Task.detached(priority: .userInitiated) { () throws -> Int in
                let (lines, status) = try await API.checkEvents(job: id, from: from, token: token)
                guard status == 200 else { return status }
                for try await line in lines {
                    if inbox.put(line) { Task { @MainActor in self.drain(id, inbox, session: session) } }
                }
                return status
            }
            do {
                status = try await withTaskCancellationHandler { try await stream.value } onCancel: { stream.cancel() }
            } catch { status = 0 }
            guard admin.current(session), !Task.isCancelled else { return }
            drain(id, inbox, session: session)
            guard runs[id] != nil else { return }
            switch status {
            case 200: failures = 0
            case 401: stale = token; failures += 1
            case 404: lose(id, "服务器上已经找不到这次检测了。"); return
            default: failures += 1
            }
            if failures >= 6 { lose(id, "和服务器上的检测服务断开了，检测可能还在进行，稍后刷新看看。"); return }
            try? await Task.sleep(for: .seconds(failures == 0 ? 0.5 : 2))
        }
    }

    private func drain(_ id: String, _ inbox: Inbox, session: Int) {
        guard AdminStore.shared.current(session) else { return }
        for line in inbox.take() {
            guard runs[id] != nil else { return }
            guard let event = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            handle(id, event)
        }
    }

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
            let indexes = Set((event["indexes"] as? [Any] ?? []).compactMap(API.int))
            var byIndex: [Int: String] = [:]
            for item in event["accounts"] as? [[String: Any]] ?? [] {
                if let index = API.int(item["index"]), indexes.contains(index), let name = item["name"] as? String { byIndex[index] = name }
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
            await AdminStore.shared.refresh()
        }
    }

    private func cialloEvent(_ event: [String: Any], names: [Int: String]) {
        guard let index = API.int(event["index"]), let name = names[index] else { return }
        switch event["type"] as? String ?? "" {
        case "begin": live[name]?.phase = .connecting
        case "connected": live[name]?.phase = .waiting
        case "thinking": if live[name]?.phase != .replying { live[name]?.phase = .thinking }
        case "first_token":
            live[name]?.phase = .replying
            live[name]?.firstToken = API.number(event["elapsed"])
        case "delta":
            live[name]?.phase = .replying
            live[name]?.reply += event["text"] as? String ?? ""
        case "result":
            live[name]?.phase = .idle
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(CheckRecord.self, from: data) {
                if !history.contains(where: { $0.id == record.id }) {
                    history.append(record)
                    reindex()
                }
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
        guard let index = API.int(event["index"]), let name = names[index] else { return }
        if type == "sample", let round = API.int(event["round"]), live[name]?.rounds.indices.contains(round) == true {
            var value = live[name]!.rounds[round]
            value.expected = API.int(event["expected"]) ?? value.expected
            value.count = API.int(event["count"]) ?? value.count
            let state = event["state"] as? String
            value.done = state == "complete" || state == "truncated"
            value.failed = state == "failed"
            if value != live[name]!.rounds[round] { live[name]?.rounds[round] = value }
        } else if type == "result" {
            live[name]?.fingerprinting = false
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(FingerprintRecord.self, from: data) {
                if !fingerprints.contains(where: { $0.id == record.id }) {
                    fingerprints.append(record)
                    reindex()
                }
                latestFingerprint[name] = record
            }
        }
    }

    // MARK: Marks and keys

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
        if let list = recordsByAccount[record.account] {
            for i in list.indices where list[i].id == record.id { recordsByAccount[record.account]?[i].mark = value }
        }
        if latest[record.account]?.id == record.id { latest[record.account]?.mark = value }
        Task {
            let done = await script(["--mark", record.time, record.account, value ?? "清除"])
            if done.status != 0 { say("标记没有保存：\(done.err)") }
        }
    }

    private func editKeys(_ change: (inout [KeyEntry]) -> Void) async -> String? {
        let read = await script(["--accounts-json"])
        guard var entries = (try? JSONDecoder().decode(KeyFile.self, from: read.out))?.accounts else { return "读取 Key 配置失败：\(read.err)" }
        change(&entries)
        guard let body = try? JSONEncoder().encode(entries) else { return "Key 配置无法编码" }
        let saved = await script(["--save-accounts"], input: body)
        return saved.status == 0 ? nil : "保存 Key 配置失败：\(saved.err)"
    }

    private var strangers: Set<String> = []

    /// An account renamed on the server would leave its key, history and marks behind under the old name; the key
    /// on the server still says which account it was opened for, so they follow the new name.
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

    /// Deletes an account everywhere: from the server (with its check group and key) and its key in the records.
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

    /// Has the service build the fingerprint check's Python environment on the server, and waits for it. Signing
    /// out stops the waiting.
    func installFingerprintEnv() async {
        guard !installing else { return }
        installing = true
        let task = Task { await install(session: AdminStore.shared.session) }
        installTask = task
        await task.value
        if installTask == task { installTask = nil }
    }

    private func install(session: Int) async {
        let admin = AdminStore.shared
        func current() -> Bool { admin.current(session) && !Task.isCancelled }
        defer { if current() { installing = false } }
        say("正在服务器上安装指纹检测环境…")
        let started = await admin.checks("setup-fingerprint", method: "POST")
        guard current() else { return }
        if case .failure(let failure) = started { say("安装失败：\(failure.message)"); return }
        var problem: String?
        for _ in 0..<200 {
            try? await Task.sleep(for: .seconds(3))
            guard current() else { return }
            let read = await admin.checks("data")
            guard current() else { return }
            guard case .success(let data) = read, let bundle = try? JSONDecoder().decode(CheckBundle.self, from: data) else { continue }
            apply(bundle, session: session)
            installing = true
            if bundle.fingerprint_installing != true { problem = bundle.fingerprint_setup_error; break }
        }
        say(hasFingerprintEnv ? "指纹检测环境已就绪" : "安装失败：\(problem ?? "等了 10 分钟还没装好")")
    }

    /// The records as a spreadsheet, made on the server, for the share sheet.
    func exportCSV() async -> URL? {
        switch await AdminStore.shared.checks("export") {
        case .failure(let failure): say("导出失败：\(failure.message)"); return nil
        case .success(let data):
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("history.csv")
            do { try data.write(to: url, options: .atomic) } catch { say("导出失败：\(error.localizedDescription)"); return nil }
            return url
        }
    }

    #if targetEnvironment(simulator)
    /// Fills the store with made-up records, for looking at the pages in the simulator without a server.
    func demo(keys: [CheckKey], history: [CheckRecord], fingerprints: [FingerprintRecord]) {
        self.keys = keys; self.history = history; self.fingerprints = fingerprints
        model = "gpt-5.1-codex"; effort = "low"; fingerprintModel = "gpt-5.1-codex"; hasFingerprintEnv = true; loaded = true
        var newest: [String: CheckRecord] = [:]
        for record in history { newest[record.account] = record }
        latest = newest
        latestFingerprint = Dictionary(fingerprints.map { ($0.account, $0) }, uniquingKeysWith: { _, new in new })
        reindex()
    }
    #endif
}

/// Lines read off the network, handed over to the main actor in batches.
private final class Inbox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    private var queued = false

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
