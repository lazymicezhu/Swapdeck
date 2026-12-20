import SwiftUI
import AppKit
import Observation

/// 用量's 降智检测 (Dev edition): 站点's Ciallo and fingerprint checks of the Claude relay and the Codex account in use,
/// asked through the real command-line tools (`claude -p`, `codex exec`) by cli_fingerprint.py. Codex runs with this
/// Mac's own setup (~/.codex), as the desktop app does: a bare one answers Ciallo differently. Two checks apart, as
/// on 站点: Ciallo (one line) and the fingerprint (three questions, one after another). One check at a time. Opened by double-clicking 用量 in the dock, beside the page, like 站点's 详情.
@Observable @MainActor
final class UsageDetail {
    static let shared = UsageDetail()
    var expanded = false

    func show() {
        withAnimation(.easeOut(duration: 0.14)) { expanded = true }
        WindowManager.shared.showMain()
    }

    func close() {
        WindowManager.shared.setExpanded(false) {
            withAnimation(.easeOut(duration: 0.14)) { self.expanded = false }
        }
    }
}

/// A Claude relay or a Codex account, as a line to check.
struct CLILine: Identifiable, Hashable {
    enum Tool: Hashable { case claude, codex }
    let id: UUID
    let name: String
    let tool: Tool
    var key: String { id.uuidString }
    var toolName: String { tool == .claude ? "Claude Code" : "Codex" }
}

@Observable @MainActor
final class CLICheckStore {
    static let shared = CLICheckStore()

    private(set) var records: [FingerprintRecord] = []
    private(set) var cialloRecords: [CheckRecord] = []
    /// By line id.
    private(set) var live: [UUID: CheckLive] = [:]
    struct Job: Hashable { let id: UUID; let kind: CheckKind }
    /// Waiting their turn, in order; `current` is being asked now.
    private(set) var queue: [Job] = []
    private(set) var current: Job?
    /// Checks in this run so far (done, now and waiting), for 检测中 n/m.
    private(set) var batch = 0
    private(set) var status: String?
    private(set) var message: String?
    private(set) var loaded = false
    /// Reaches the script being run, also before it has started, so a stop then still ends it.
    private var gate: ProcessGate?
    private var stopping = false

    nonisolated static var history: URL { CheckFiles.dir.appendingPathComponent("cli_fingerprint.jsonl") }
    nonisolated static var cialloHistory: URL { CheckFiles.dir.appendingPathComponent("cli_ciallo.jsonl") }
    static let claudeModel = "claude-opus-5-5"
    static let codexModel = "gpt-6.2-astra"

    var running: Bool { current != nil }
    var done: Int { batch - queue.count - (current == nil ? 0 : 1) }

    /// Only the ones in use: the Claude relay the apps point at, and the Codex account signed in now.
    var lines: [CLILine] {
        let claude = ClaudeStore.shared.activeID.flatMap { id in ClaudeStore.shared.providers.first { $0.id == id && $0.subscription != true } }
        return (claude.map { [CLILine(id: $0.id, name: $0.displayName, tool: .claude)] } ?? [])
            + (CodexStore.shared.active.map { [CLILine(id: $0.id, name: $0.displayName, tool: .codex)] } ?? [])
    }

    func records(for line: CLILine) -> [FingerprintRecord] { records.filter { $0.account == line.key } }
    func latest(_ line: CLILine) -> FingerprintRecord? { records.last { $0.account == line.key } }
    func ciallos(for line: CLILine) -> [CheckRecord] { cialloRecords.filter { $0.account == line.key } }
    /// The newest Ciallo, failed or not, as on 站点.
    func latestCiallo(_ line: CLILine) -> CheckRecord? { ciallos(for: line).last }

    func model(_ line: CLILine) -> String { line.tool == .claude ? Self.claudeModel : Self.codexModel }

    // MARK: Loading

    func load() async {
        if !loaded { CheckFiles.prepare() }
        loaded = true
        let (prints, ciallos) = await Task.detached { (Self.read(FingerprintRecord.self, Self.history), Self.read(CheckRecord.self, Self.cialloHistory)) }.value
        records = prints.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        cialloRecords = ciallos.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
    }

    nonisolated private static func read<T: Decodable>(_ type: T.Type, _ url: URL) -> [T] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        let decoder = JSONDecoder()
        return data.split(separator: 0x0A).compactMap { try? decoder.decode(T.self, from: Data($0)) }
    }

    // MARK: Checking

    var hasFingerprintEnv: Bool { FileManager.default.fileExists(atPath: CheckFiles.venvPython) }
    private var installing = false
    /// Asked for while the environment is being put in place: run once it is there.
    private var deferred: [Job] = []

    func checkAll(_ kind: CheckKind) { enqueue(lines.map { Job(id: $0.id, kind: kind) }) }
    func check(_ line: CLILine, _ kind: CheckKind) { enqueue([Job(id: line.id, kind: kind)]) }
    func waiting(_ line: CLILine, _ kind: CheckKind) -> Bool { queue.contains(Job(id: line.id, kind: kind)) }
    func now(_ line: CLILine, _ kind: CheckKind) -> Bool { current == Job(id: line.id, kind: kind) }

    private func enqueue(_ jobs: [Job]) {
        // The fingerprint runs here, in its own Python environment: put in place the first time it is asked for.
        if jobs.contains(where: { $0.kind == .fingerprint }), !hasFingerprintEnv {
            deferred += jobs.filter { !deferred.contains($0) }
            guard !installing else { return }
            installing = true
            message = "正在本机安装指纹检测环境…"
            Task {
                let problem = await CheckFiles.installEnv()
                installing = false
                let held = deferred
                deferred = []
                if let problem { message = "安装指纹检测环境失败：\(problem)" } else if !held.isEmpty { enqueue(held) }
            }
            return
        }
        let fresh = jobs.filter { $0 != current && !queue.contains($0) }
        guard !fresh.isEmpty else { return }
        if current == nil { batch = 0 }
        queue += fresh
        batch += fresh.count
        message = nil
        if current == nil { next() }
    }

    /// Ends the line being asked and lets the rest go.
    func stop() {
        deferred = []
        guard current != nil else { return }
        stopping = true
        queue = []
        gate?.cancel()
    }

    private func next() {
        guard !stopping, !queue.isEmpty else {
            current = nil; stopping = false; queue = []; status = nil
            return
        }
        let job = queue.removeFirst()
        let id = job.id
        guard let line = lines.first(where: { $0.id == id }) else { next(); return }
        current = job
        var state = live[id] ?? CheckLive()
        switch job.kind {
        case .ciallo: state.phase = .connecting; state.error = nil; state.lastFingerprint = false
        case .fingerprint: state.fingerprinting = true; state.rounds = [.init(), .init(), .init()]; state.fingerprintError = nil; state.lastFingerprint = true
        }
        live[id] = state
        var target: [String: Any]
        switch prepare(line) {
        case .success(let value): target = value
        case .failure(let failure):
            if job.kind == .ciallo { live[id]?.phase = .idle; live[id]?.error = failure.text }
            else { live[id]?.fingerprinting = false; live[id]?.fingerprintError = failure.text }
            next()
            return
        }
        target["kind"] = job.kind == .ciallo ? "ciallo" : "fingerprint"
        Task { await run(line, kind: job.kind, target: target); next() }
    }

    private struct Failure: Error { let text: String }

    /// What cli_fingerprint.py is told on stdin; the key goes no further than its temporary folder.
    private func prepare(_ line: CLILine) -> Result<[String: Any], Failure> {
        var target: [String: Any] = ["id": line.key, "name": line.name]
        switch line.tool {
        case .claude:
            guard let provider = ClaudeStore.shared.providers.first(where: { $0.id == line.id }), let root = provider.root else { return .failure(Failure(text: "线路地址不对")) }
            guard let token = Secrets.get(provider.keyAccount), !token.isEmpty else { return .failure(Failure(text: "没有这条线路的 Key")) }
            guard let bin = Self.find(["~/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "~/.claude/local/claude"]) else { return .failure(Failure(text: "没找到 claude 命令行")) }
            target["cli"] = "claude"
            target["claude"] = ["bin": bin, "base_url": root.absoluteString, "token": token, "model": Self.claudeModel]
        case .codex:
            guard CodexStore.shared.activeID == line.id else { return .failure(Failure(text: "这个账号已经不在用了")) }
            guard let bin = Self.find(["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                                       "/Applications/Codex.app/Contents/Resources/codex", "/opt/homebrew/bin/codex", "/usr/local/bin/codex"]) else {
                return .failure(Failure(text: "没找到 codex 命令行"))
            }
            // Its login, relay and the rest come from ~/.codex as they stand; only the model and effort are fixed.
            target["cli"] = "codex"
            target["codex"] = ["bin": bin, "model": Self.codexModel, "effort": "medium"]
        }
        return .success(target)
    }

    private static func find(_ paths: [String]) -> String? {
        paths.map { NSString(string: $0).expandingTildeInPath }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private func run(_ line: CLILine, kind: CheckKind, target: [String: Any]) async {
        let p = Process()
        // Ciallo needs nothing beyond the system's Python; the fingerprint needs its own environment.
        p.executableURL = URL(fileURLWithPath: hasFingerprintEnv ? CheckFiles.venvPython : "/usr/bin/python3")
        p.arguments = [CheckFiles.cliFingerprintScript, "--events"]
        p.currentDirectoryURL = CheckFiles.dir
        var env = ProcessInfo.processInfo.environment
        env["PYTHONIOENCODING"] = "utf-8"
        env["PYTHONUNBUFFERED"] = "1"
        let home = NSHomeDirectory()
        env["PATH"] = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin", env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"].joined(separator: ":")
        p.environment = env
        let input = Pipe()
        p.standardInput = input
        if let data = try? JSONSerialization.data(withJSONObject: target) { input.fileHandleForWriting.write(data) }
        try? input.fileHandleForWriting.close()
        let gate = ProcessGate()
        // Stopped between being picked and getting here: not started at all.
        if stopping { gate.cancel() }
        self.gate = gate
        let stderr = await CheckStore.shared.stream(p, gate: gate) { event in self.event(event, line: line, kind: kind) }
        self.gate = nil
        status = nil
        let why = "检测脚本意外退出。" + stderr.split(separator: "\n").suffix(2).joined(separator: " ")
        if kind == .ciallo, live[line.id]?.running == true {
            live[line.id]?.phase = .idle
            if !stopping { live[line.id]?.error = why }
        }
        if kind == .fingerprint, live[line.id]?.fingerprinting == true {
            live[line.id]?.fingerprinting = false
            if !stopping { live[line.id]?.fingerprintError = why }
        }
        await load()
    }

    private func event(_ event: [String: Any], line: CLILine, kind: CheckKind) {
        let id = line.id
        switch event["type"] as? String ?? "" {
        case "status": status = event["message"] as? String
        case "ready": status = nil
        case "fatal":
            let text = event["message"] as? String ?? "未知错误"
            if kind == .ciallo { live[id]?.phase = .idle; live[id]?.error = text }
            else { live[id]?.fingerprinting = false; live[id]?.fingerprintError = text }
        case "ciallo_start":
            live[id]?.phase = .waiting
        case "ciallo":
            live[id]?.phase = .idle
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(CheckRecord.self, from: data) {
                cialloRecords.append(record)
                live[id]?.error = record.error
            }
        case "sample":
            guard let round = event["round"] as? Int, live[id]?.rounds.indices.contains(round) == true else { return }
            var value = live[id]!.rounds[round]
            value.expected = event["expected"] as? Int ?? value.expected
            value.count = event["count"] as? Int ?? value.count
            let state = event["state"] as? String
            value.done = state == "complete"
            value.failed = state == "failed"
            live[id]?.rounds[round] = value
        case "result":
            live[id]?.fingerprinting = false
            if let data = try? JSONSerialization.data(withJSONObject: event["record"] ?? [:]),
               let record = try? JSONDecoder().decode(FingerprintRecord.self, from: data) {
                records.append(record)
                live[id]?.fingerprintError = record.error
            }
        default: break
        }
    }
}

// MARK: The pane

struct UsageDetailView: View {
    private var store = CLICheckStore.shared

    var body: some View {
        HStack(spacing: 0) {
            Rectangle().fill(Color.primary.opacity(0.07)).frame(width: 1)
            ScrollView {
                UsageCheckPane()
                    .frame(maxWidth: 760, alignment: .leading)
                    .padding(.horizontal, 30).padding(.top, 18).padding(.bottom, 36)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        // Read once; checks add their own results, and the refresh button reads the files again.
        .task { if !store.loaded { await store.load() } }
    }
}

private struct UsageCheckPane: View {
    private var store = CLICheckStore.shared

    var body: some View {
        let lines = store.lines
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("降智检测").font(.system(size: 20, weight: .semibold))
                    if let message = store.message {
                        Text(message).foregroundStyle(Palette.warn).font(.system(size: 11)).lineLimit(1)
                    } else if let status = store.status {
                        Text(status).foregroundStyle(.secondary).font(.system(size: 11)).lineLimit(1)
                    }
                }
                Spacer()
                if store.running {
                    HStack(spacing: 10) {
                        Text("检测中 \(store.done + 1)/\(store.batch)").font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                        SiteLink(title: "停止") { store.stop() }
                    }
                } else {
                    HStack(spacing: 14) {
                        SiteLink(title: "全部检测", enabled: !lines.isEmpty) { store.checkAll(.ciallo) }
                            .help("对在用的线路做一次 Ciallo 检测")
                        SiteLink(title: "全部指纹检测", enabled: !lines.isEmpty) { store.checkAll(.fingerprint) }
                    }
                }
            }
            LinesSheet(lines: lines).padding(.top, 24)
            // The same lanes as 站点, a lane a line: Ciallo on the main track, fingerprints under it.
            CheckLanes(lanes: lines.map { line in
                Lane(id: line.key, label: line.name, mail: line.toolName, tip: "\(line.toolName) · \(store.model(line))",
                     checks: store.ciallos(for: line).filter { $0.date != nil && $0.verdict != .failed && $0.verdict != .quota },
                     prints: store.records(for: line).filter { $0.date != nil && $0.error == nil && $0.prediction != nil })
            })
            .padding(.top, 24)
        }
    }
}

private struct LinesSheet: View {
    let lines: [CLILine]
    private var store = CLICheckStore.shared

    init(lines: [CLILine]) { self.lines = lines }

    var body: some View {
        let claude = lines.filter { $0.tool == .claude }.count
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "线路", note: "Claude \(claude) · Codex \(lines.count - claude)")
            SiteSheet {
                HStack(spacing: 14) {
                    Text("线路").frame(maxWidth: .infinity, alignment: .leading)
                    Text("请求的模型").frame(width: 112, alignment: .leading)
                    Text("Ciallo").frame(width: 50, alignment: .leading)
                    Text("指纹").frame(width: 180, alignment: .leading)
                    Text("").frame(width: 49, alignment: .trailing)
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
                ForEach(lines) { line in
                    Hairline()
                    row(line)
                }
            }
        }
    }

    private func row(_ line: CLILine) -> some View {
        let last = store.latest(line)
        let live = store.live[line.id]
        let cialloNow = store.now(line, .ciallo)
        let printNow = store.now(line, .fingerprint)
        let cialloQueued = store.waiting(line, .ciallo)
        let printQueued = store.waiting(line, .fingerprint)
        let busy = cialloNow || printNow || cialloQueued || printQueued
        let env = store.hasFingerprintEnv
        return HStack(spacing: 14) {
            Text(line.name).font(.system(size: 12, weight: .semibold))
                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                .help(line.toolName)
            Text(store.model(line)).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(1).frame(width: 112, alignment: .leading)
            ciallo(line, live: live, now: cialloNow, queued: cialloQueued)
                .font(.system(size: 11.5)).lineLimit(1).frame(width: 50, alignment: .leading)
            Group {
                if printNow, let live, live.fingerprinting {
                    FingerprintProgress(live: live).frame(width: 110)
                } else if printNow {
                    Text("准备中").foregroundStyle(.secondary)
                } else if printQueued {
                    Text("排队").foregroundStyle(.tertiary)
                } else if let error = live?.fingerprintError ?? last?.error {
                    Text("失败：" + error).foregroundStyle(Palette.warn).help(error)
                } else if let last, let prediction = last.prediction {
                    Text(prediction + (last.probability.map { " " + SiteText.percent($0) } ?? "")).foregroundStyle(last.match == false ? Palette.alarm : Color.primary).help(SiteText.fingerprintHelp(last))
                } else {
                    Text("—").foregroundStyle(.tertiary)
                }
            }
            .font(.system(size: 11.5)).lineLimit(1).truncationMode(.tail).frame(width: 180, alignment: .leading)
            HStack(spacing: 5) {
                RowButton(symbol: "play.fill", mine: cialloNow, enabled: !busy,
                          help: cialloNow ? "停止正在进行的检测" : "Ciallo 检测这条线路") {
                    cialloNow ? store.stop() : store.check(line, .ciallo)
                }
                RowButton(symbol: "touchid", mine: printNow, enabled: !busy,
                          help: printNow ? "停止正在进行的检测"
                              : env ? "指纹检测这条线路" : "指纹检测这条线路（第一次会先在本机安装指纹环境）") {
                    printNow ? store.stop() : store.check(line, .fingerprint)
                }
            }
            .frame(width: 49, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 10)
    }

    /// The last Ciallo's verdict as on 站点; what it replied is under the pointer.
    @ViewBuilder private func ciallo(_ line: CLILine, live: CheckLive?, now: Bool, queued: Bool) -> some View {
        if now {
            Text("等待").foregroundStyle(.secondary)
        } else if queued {
            Text("排队").foregroundStyle(.tertiary)
        } else if let error = live?.error, store.latestCiallo(line)?.error != error {
            // Could not even start (no key, no command line).
            Text("失败").foregroundStyle(Palette.warn).help(error)
        } else if let record = store.latestCiallo(line) {
            let said = (record.ok ? record.reply : record.error)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch record.verdict {
            case .normal: Text("正常").help(said)
            case .abnormal: Text("异常").foregroundStyle(Palette.alarm).help(said)
            case .unmarked: Text("待标记").foregroundStyle(.secondary).help(said)
            case .quota: Text("额度用尽").foregroundStyle(Palette.warn).help(said)
            case .failed: Text("失败").foregroundStyle(Palette.warn).help(said)
            }
        } else {
            Text("—").foregroundStyle(.tertiary)
        }
    }
}
