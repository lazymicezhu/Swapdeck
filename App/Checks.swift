import Foundation
import Observation

/// Ciallo and fingerprint checks of the relay's upstream accounts. The checking itself is done by ciallo.py and
/// fingerprint.py, unchanged from the Ciallo desktop app this came from: they send the requests, judge the replies
/// and keep the history, marks and keys in their own folder. This store runs them and reads what they write.
@MainActor
enum CheckFiles {
    nonisolated static let dir = Disk.base.appendingPathComponent("Ciallo", isDirectory: true)
    nonisolated static var script: String { dir.appendingPathComponent("ciallo.py").path }
    nonisolated static var fingerprintScript: String { dir.appendingPathComponent("fingerprint.py").path }
    nonisolated static var venvPython: String { dir.appendingPathComponent(".venv/bin/python").path }
    nonisolated static var cliFingerprintScript: String { dir.appendingPathComponent("cli_fingerprint.py").path }
    private static let scripts = ["ciallo.py", "fingerprint.py", "cli_fingerprint.py", "setup_fingerprint.sh", "codex_ciallo_context.json"]
    private static let records = ["ciallo.config.json", "history.jsonl", "marks.json", "fingerprint.jsonl", "codex_ciallo_context.json"]

    /// The Desktop's Ciallo folder could not be read (no access to Desktop yet); nil once it has been carried over.
    private(set) static var importNote: String?

    /// The scripts become the ones built into the app; the first time, the Ciallo app's history, marks and keys
    /// are carried over from its folder on the Desktop.
    static func prepare() {
        let fm = FileManager.default
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("ciallo") {
            for name in scripts {
                let from = bundled.appendingPathComponent(name), to = dir.appendingPathComponent(name)
                guard let data = try? Data(contentsOf: from), data != (try? Data(contentsOf: to)) else { continue }
                try? data.write(to: to, options: .atomic)
            }
        }
        importOnce()
    }

    /// Once only. Without access it does not count as done and is tried again next time; checks recorded in between
    /// go after the old ones.
    private static func importOnce() {
        let done = "ciallo.imported"
        guard !UserDefaults.standard.bool(forKey: done) else { return }
        let fm = FileManager.default
        let old = URL(fileURLWithPath: NSHomeDirectory() + "/Desktop/Ciallo")
        do {
            _ = try fm.contentsOfDirectory(atPath: old.path)
        } catch let error as NSError {
            if error.domain == NSCocoaErrorDomain, error.code == NSFileReadNoSuchFileError {
                UserDefaults.standard.set(true, forKey: done)
            } else {
                importNote = "读不到桌面的 Ciallo 文件夹，原来的检测历史还没带过来：在 系统设置 › 隐私与安全性 › 文件与文件夹 里允许访问「桌面」后重开应用。"
            }
            return
        }
        for name in records {
            let from = old.appendingPathComponent(name), to = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: from.path) else { continue }
            if !fm.fileExists(atPath: to.path) {
                try? fm.copyItem(at: from, to: to)
            } else if name.hasSuffix(".jsonl"), let before = try? Data(contentsOf: from), let after = try? Data(contentsOf: to), !after.starts(with: before) {
                try? (before + after).write(to: to, options: .atomic)
            }
        }
        importNote = nil
        UserDefaults.standard.set(true, forKey: done)
    }

    nonisolated static func process(_ args: [String], fingerprint: Bool = false, extra: [String: String] = [:]) -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: fingerprint ? venvPython : "/usr/bin/python3")
        p.arguments = [fingerprint ? fingerprintScript : script] + args
        var env = ProcessInfo.processInfo.environment.merging(extra) { _, new in new }
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONUNBUFFERED"] = "1"
        p.environment = env
        return p
    }

    /// Runs ciallo.py to the end, off the main thread.
    nonisolated static func run(_ args: [String], input: Data? = nil) async -> (out: Data, err: String, status: Int32) {
        await Task.detached(priority: .userInitiated) {
            let p = process(args)
            let out = Pipe(), err = Pipe(), inp = Pipe()
            p.standardOutput = out; p.standardError = err; p.standardInput = inp
            do { try p.run() } catch { return (Data(), "无法运行 python3：\(error.localizedDescription)", -1) }
            if let input { inp.fileHandleForWriting.write(input) }
            try? inp.fileHandleForWriting.close()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return (data, text.trimmingCharacters(in: .whitespacesAndNewlines), p.terminationStatus)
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
    /// The one-account group ran out of quota (503): says nothing about the account.
    var quota: Bool { !ok && (status == 503 || (error ?? "").lowercased().contains("service temporarily unavailable")) }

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
}

private struct KeyEntry: Codable {
    var label: String
    var name: String
    var api_key: String
}

private struct KeyFile: Decodable { let accounts: [KeyEntry] }

/// A check in progress, or the one just finished, for one account.
struct CheckLive: Hashable {
    enum Phase: Hashable { case idle, locating, connecting, waiting, thinking, replying }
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
        case .connecting: return "连接中"
        case .waiting: return "等待响应"
        case .thinking: return "思考中"
        case .replying: return "回复中"
        }
    }
}

enum CheckKind { case ciallo, fingerprint }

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
    /// Accounts whose key is being opened on the server.
    private(set) var preparing: Set<Int> = []
    private(set) var fingerprintStatus: String?
    private(set) var installing = false
    private(set) var message: String?
    private var messageTask: Task<Void, Never>?
    private var runs = 0
    /// The scripts now running, and whether they were told to stop rather than left to finish.
    private var processes: [Process] = []
    private var stopping = false

    var busy: Bool { runs > 0 || !preparing.isEmpty }
    var hasFingerprintEnv: Bool { FileManager.default.fileExists(atPath: CheckFiles.venvPython) }

    func say(_ text: String?) {
        message = text
        messageTask?.cancel()
        messageTask = MessageExpiry.schedule(text) { [weak self] in self?.message = nil }
    }

    func hasKey(_ name: String) -> Bool { keys.contains { $0.name == name } }
    func records(for name: String) -> [CheckRecord] { history.filter { $0.account == name } }

    // MARK: Loading

    /// Reads what the scripts have on disk. No network.
    func load() async {
        if !loaded {
            CheckFiles.prepare()
            if let note = CheckFiles.importNote { say(note) }
        }
        let result = await CheckFiles.run(["--app-data-json"])
        loaded = true
        guard let bundle = try? JSONDecoder().decode(CheckBundle.self, from: result.out) else {
            if !result.err.isEmpty { say("读取检测数据失败：\(result.err)") }
            return
        }
        keys = bundle.configured_accounts
        history = bundle.history
        fingerprints = bundle.fingerprints
        model = bundle.model; effort = bundle.effort; fingerprintModel = bundle.fingerprint_model
        // The newest check that says something about the account: one refused for quota does not replace it.
        var newest: [String: CheckRecord] = [:]
        for record in bundle.history where !record.quota { newest[record.account] = record }
        for record in bundle.history where newest[record.account] == nil { newest[record.account] = record }
        latest = newest
        latestFingerprint = Dictionary(bundle.fingerprints.map { ($0.account, $0) }, uniquingKeysWith: { _, new in new })
        RemovedAccounts.shared.update()
    }

    // MARK: Checking

    /// Checks one of the relay's accounts, opening its own group and key on the server first when there is no key
    /// for it here. The key is filed under the account's name on the relay, so earlier history under that name
    /// carries on.
    func check(_ account: ServerAccount, kind: CheckKind) async {
        guard !preparing.contains(account.id) else { return }
        if !hasKey(account.name) {
            preparing.insert(account.id)
            defer { preparing.remove(account.id) }
            let key: String
            switch await AdminStore.shared.checkKey(for: account) {
            case .success(let value): key = value
            case .failure(let failure): say(failure.message); return
            }
            if let error = await editKeys({ $0.append(KeyEntry(label: account.label, name: account.name, api_key: key)) }) { say(error); return }
            await load()
        }
        run(kind, names: [account.name])
    }

    func run(_ kind: CheckKind, names: [String]) {
        switch kind {
        case .ciallo: runCiallo(names)
        case .fingerprint: runFingerprint(names)
        }
    }

    /// Ends every check now running. What an account had already answered is kept; the rest is left as it was.
    func stop() {
        guard runs > 0 else { return }
        stopping = true  // also keeps a Ciallo run still looking up exits from starting
        for process in processes where process.isRunning { process.terminate() }
    }

    private func finished(_ process: Process) {
        runs -= 1
        processes.removeAll { $0 === process }
    }

    private func targets(_ names: [String], skip: (CheckLive) -> Bool) -> [CheckKey] {
        keys.filter { names.contains($0.name) && !skip(live[$0.name] ?? CheckLive()) }
    }

    private func runCiallo(_ names: [String]) {
        let targets = targets(names) { $0.running }
        guard !targets.isEmpty else { return }
        for target in targets {
            var state = live[target.name] ?? CheckLive()
            state.phase = .locating; state.reply = ""; state.firstToken = nil; state.error = nil; state.lastFingerprint = false
            live[target.name] = state
        }
        let byIndex = Dictionary(uniqueKeysWithValues: targets.map { ($0.index, $0.name) })
        runs += 1
        Task {
            // Each account claims the time zone of the IP its requests leave from.
            let (exits, problems) = await CheckExits.lookup(targets.map(\.name))
            if stopping {
                runs -= 1
                for name in byIndex.values where live[name]?.phase == .locating { live[name]?.phase = .idle }
                if runs == 0 { stopping = false }
                return
            }
            if !problems.isEmpty { say("这些账号用快照默认时区：" + problems.joined(separator: "；")) }
            let json = (try? JSONEncoder().encode(exits)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
            for name in byIndex.values where live[name]?.phase == .locating { live[name]?.phase = .connecting }
            let process = CheckFiles.process(["--events"] + targets.map { String($0.index) }, extra: ["CIALLO_EXITS": json])
            processes.append(process)
            let stderr = await stream(process) { event in
                self.cialloEvent(event, names: byIndex)
            }
            finished(process)
            for name in byIndex.values where live[name]?.running == true {
                live[name]?.phase = .idle
                if !stopping { live[name]?.error = "检测脚本意外退出。" + stderr }
            }
            if runs == 0 { stopping = false }
            await load()
            // What the check used shows on the server right away, not at the next minute.
            await AdminStore.shared.refresh()
        }
    }

    private func cialloEvent(_ event: [String: Any], names: [Int: String]) {
        let type = event["type"] as? String ?? ""
        if type == "fatal" {
            for name in names.values where live[name]?.running == true {
                live[name]?.phase = .idle
                live[name]?.error = event["message"] as? String ?? "未知错误"
            }
            return
        }
        guard let index = event["index"] as? Int, let name = names[index] else { return }
        switch type {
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
                history.append(record)
                if !record.quota || latest[name] == nil { latest[name] = record }
            }
        default: break
        }
    }

    private func runFingerprint(_ names: [String]) {
        guard hasFingerprintEnv else { say("还没有安装指纹检测环境，在「账号」右边的菜单里安装。"); return }
        let targets = targets(names) { $0.fingerprinting }
        guard !targets.isEmpty else { return }
        for target in targets {
            var state = live[target.name] ?? CheckLive()
            state.fingerprinting = true; state.rounds = [.init(), .init(), .init()]; state.fingerprintError = nil; state.lastFingerprint = true
            live[target.name] = state
        }
        fingerprintStatus = "正在准备指纹参考库…"
        let byIndex = Dictionary(uniqueKeysWithValues: targets.map { ($0.index, $0.name) })
        let process = CheckFiles.process(["--events"] + targets.map { String($0.index) }, fingerprint: true)
        processes.append(process)
        runs += 1
        Task {
            let stderr = await stream(process) { event in
                self.fingerprintEvent(event, names: byIndex)
            }
            finished(process)
            fingerprintStatus = nil
            for name in byIndex.values where live[name]?.fingerprinting == true {
                live[name]?.fingerprinting = false
                if !stopping { live[name]?.fingerprintError = "指纹检测脚本意外退出。" + stderr }
            }
            if runs == 0 { stopping = false }
            await load()
            // What the check used shows on the server right away, not at the next minute.
            await AdminStore.shared.refresh()
        }
    }

    private func fingerprintEvent(_ event: [String: Any], names: [Int: String]) {
        let type = event["type"] as? String ?? ""
        switch type {
        case "status": fingerprintStatus = event["message"] as? String; return
        case "ready": fingerprintStatus = nil; return
        case "fatal":
            for name in names.values where live[name]?.fingerprinting == true {
                live[name]?.fingerprinting = false
                live[name]?.fingerprintError = event["message"] as? String ?? "未知错误"
            }
            return
        default: break
        }
        guard let index = event["index"] as? Int, let name = names[index] else { return }
        if type == "sample", let round = event["round"] as? Int, live[name]?.rounds.indices.contains(round) == true {
            var value = live[name]!.rounds[round]
            value.expected = event["expected"] as? Int ?? value.expected
            value.count = event["count"] as? Int ?? value.count
            let state = event["state"] as? String
            value.done = state == "complete" || state == "truncated"
            value.failed = state == "failed"
            live[name]?.rounds[round] = value
        } else if type == "result" {
            live[name]?.fingerprinting = false
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(FingerprintRecord.self, from: data) {
                fingerprints.append(record)
                latestFingerprint[name] = record
            }
        }
    }

    /// Runs a script that prints one JSON event per line, handing each to `handle` here. Returns what it wrote to
    /// stderr.
    func stream(_ process: Process, handle: @escaping @MainActor ([String: Any]) -> Void) async -> String {
        await Task.detached(priority: .userInitiated) {
            let out = Pipe(), err = Pipe()
            process.standardOutput = out; process.standardError = err
            do { try process.run() } catch { return "无法启动：\(error.localizedDescription)" }
            let reader = out.fileHandleForReading
            var buffer = Data()
            func emit(_ line: Data) async {
                let copy = Data(line)
                await MainActor.run {
                    if let event = try? JSONSerialization.jsonObject(with: copy) as? [String: Any] { handle(event) }
                }
            }
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    await emit(buffer[buffer.startIndex..<newline])
                    buffer.removeSubrange(buffer.startIndex...newline)
                }
            }
            if !buffer.isEmpty { await emit(buffer) }
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            process.waitUntilExit()
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }

    // MARK: Marks and keys

    /// 正常 or 异常 by hand, or nil to clear.
    func mark(_ record: CheckRecord, _ value: String?) {
        for i in history.indices where history[i].id == record.id { history[i].mark = value }
        if latest[record.account]?.id == record.id { latest[record.account]?.mark = value }
        Task { _ = await CheckFiles.run(["--mark", record.time, record.account, value ?? "清除"]) }
    }

    /// Rewrites the key list through ciallo.py, which keeps the rest of its settings.
    private func editKeys(_ change: (inout [KeyEntry]) -> Void) async -> String? {
        let read = await CheckFiles.run(["--accounts-json"])
        guard var entries = (try? JSONDecoder().decode(KeyFile.self, from: read.out))?.accounts else { return "读取 Key 配置失败：\(read.err)" }
        change(&entries)
        guard let body = try? JSONEncoder().encode(entries) else { return "Key 配置无法编码" }
        let saved = await CheckFiles.run(["--save-accounts"], input: body)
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
        let read = await CheckFiles.run(["--accounts-json"])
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
        let done = await CheckFiles.run(["--rename-accounts"], input: body)
        if done.status != 0 { say("跟随服务器改名失败：\(done.err)"); return }
        await load()
        say("服务器上有 \(renames.count) 个账号改了名，检测记录已跟到新名字下")
    }

    /// Forgets the key kept here for an account; its history and marks stay.
    func removeKey(_ name: String) async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        if let error = await editKeys({ $0.removeAll { $0.name == name } }) { say(error) }
        await load()
    }

    /// Deletes an account everywhere: from the server (with its check group and key) and its key here.
    /// Its history and marks stay on disk, but nothing shows it any more.
    func deleteAccount(_ account: SiteAccount) async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        if let server = account.server, let error = await AdminStore.shared.deleteAccount(server) { say(error); return }
        if account.key != nil, let error = await editKeys({ $0.removeAll { $0.name == account.name } }) { say(error) }
        await load()
        say("已删除 \(account.label)")
    }

    /// Deletes for good what is kept here for accounts gone from the server: their keys, history, fingerprints and marks.
    func forget(_ names: [String]) async {
        guard !busy else { say("检测进行中，稍后再试。"); return }
        guard let body = try? JSONEncoder().encode(names) else { return }
        let done = await CheckFiles.run(["--forget-accounts"], input: body)
        if done.status != 0 { say("删除记录失败：\(done.err)"); return }
        await load()
        say(names.count == 1 ? "已删除这个账号的检测记录" : "已删除 \(names.count) 个账号的检测记录")
    }

    /// Removes the groups and keys opened on the server for checks, and those keys from the list here.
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

    /// Builds the fingerprint check's own Python environment (.venv beside the scripts) with setup_fingerprint.sh.
    func installFingerprintEnv() async {
        guard !installing else { return }
        installing = true
        defer { installing = false }
        say("正在安装指纹检测环境…")
        let output: String = await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [CheckFiles.dir.appendingPathComponent("setup_fingerprint.sh").path]
            let out = Pipe()
            p.standardOutput = out; p.standardError = out
            do { try p.run() } catch { return error.localizedDescription }
            let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return text
        }.value
        say(hasFingerprintEnv ? "指纹检测环境已就绪" : "安装失败：\(output.split(separator: "\n").last.map(String.init) ?? "未知错误")")
    }

    func exportCSV() async {
        let result = await CheckFiles.run(["--export"])
        say(result.status == 0 ? "已导出并打开 history.csv" : "导出失败：\(result.err)")
    }
}
