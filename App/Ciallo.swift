// Ciallo 检测：一体化多账号勾选检测（Ciallo + 指纹）与多账号时间轴统计，原是桌面上的独立应用，界面原样搬入。
// 检测逻辑与本地数据读写由 ciallo.py / fingerprint.py 提供（随应用打包，运行时放在数据目录的 Ciallo 文件夹）。

import AppKit
import SwiftUI

// MARK: - 路径与子进程辅助

/// 脚本、历史、标记和 Key 配置都在数据目录的 Ciallo 文件夹里；脚本以自身所在目录读写数据。
@MainActor
enum CialloFiles {
    nonisolated static let dir = Disk.base.appendingPathComponent("Ciallo", isDirectory: true)
    private static let scripts = ["ciallo.py", "fingerprint.py", "setup_fingerprint.sh", "codex_ciallo_context.json"]
    private static let records = ["ciallo.config.json", "history.jsonl", "marks.json", "fingerprint.jsonl", "codex_ciallo_context.json"]

    /// 每次打开窗口：脚本换成随应用打包的版本；第一次还把桌面 Ciallo 文件夹里的历史、标记和 Key 配置带过来。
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

    /// 桌面 Ciallo 文件夹读不到（没给「桌面」文件夹权限）时的提示；读到并带过来之后为 nil。
    private(set) static var importNote: String?

    /// 只带一次。没有权限时不算带过，下次打开窗口再试；这期间新产生的检测记录接在旧记录后面。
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
                importNote = "读不到桌面的 Ciallo 文件夹，原来的检测历史和 Key 还没带过来：请在 系统设置 › 隐私与安全性 › 文件与文件夹 里允许访问「桌面」，再重新打开这个窗口。"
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
}

func scriptPath() -> String { CialloFiles.dir.appendingPathComponent("ciallo.py").path }

let venvPython = { () -> String in CialloFiles.dir.appendingPathComponent(".venv/bin/python").path }

func fingerprintScript() -> String { CialloFiles.dir.appendingPathComponent("fingerprint.py").path }

func pythonProcess(_ args: [String], executable: String = "/usr/bin/python3", script: String? = nil) -> Process {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: executable)
    p.arguments = [script ?? scriptPath()] + args
    var env = ProcessInfo.processInfo.environment
    env["PYTHONIOENCODING"] = "utf-8"
    env["PYTHONUNBUFFERED"] = "1"
    p.environment = env
    return p
}

@discardableResult
func runPython(_ args: [String], input: Data? = nil) -> (Data, String, Int32) {
    let p = pythonProcess(args)
    let out = Pipe(), err = Pipe(), inp = Pipe()
    p.standardOutput = out
    p.standardError = err
    p.standardInput = inp
    do { try p.run() } catch { return (Data(), "无法运行 python3：\(error.localizedDescription)", -1) }
    if let input { inp.fileHandleForWriting.write(input) }
    try? inp.fileHandleForWriting.close()
    let data = out.fileHandleForReading.readDataToEndOfFile()
    let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    p.waitUntilExit()
    return (data, errText, p.terminationStatus)
}

// MARK: - 格式化与时间解析

let markValues = ["正常", "异常"]

private let isoStandard: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

private let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

func parseISO(_ iso: String?) -> Date? {
    guard let iso, !iso.isEmpty else { return nil }
    return isoStandard.date(from: iso) ?? isoFractional.date(from: iso)
}

func formatDate(_ date: Date, _ format: String) -> String {
    let f = DateFormatter()
    f.dateFormat = format
    return f.string(from: date)
}

func stampText(_ iso: String, format: String = "MM-dd HH:mm") -> String {
    guard let d = parseISO(iso) else { return iso }
    return formatDate(d, format)
}

func relativeTimeText(_ date: Date?, now: Date = Date()) -> String {
    guard let date else { return "从未检测" }
    let diff = max(0, now.timeIntervalSince(date))
    if diff < 60 { return "刚刚" }
    if diff < 3600 { return "\(Int(diff / 60)) 分钟前" }
    if diff < 86400 { return "\(Int(diff / 3600)) 小时前" }
    return "\(Int(diff / 86400)) 天前"
}

func secText(_ v: Double?) -> String { v.map { String(format: "%.1fs", $0) } ?? "—" }
func numText(_ v: Int?) -> String { v.map { $0.formatted() } ?? "—" }

func compactNumText(_ v: Int?) -> String {
    guard let v else { return "—" }
    if v >= 1000 { return String(format: "%.1fk", Double(v) / 1000.0) }
    return "\(v)"
}

func rateText(_ abnormal: Int, _ marked: Int) -> String {
    marked == 0 ? "—" : String(format: "%.0f%%", Double(abnormal) / Double(marked) * 100)
}

/// 当 name 带有冗余前缀（如 "GPT(越南)-xxx@gmail.com"）时提取更易读的副标题。
func shortAccountSubtitle(label: String, name: String) -> String {
    if name == label { return "" }
    if let dash = name.firstIndex(of: "-"), dash < name.index(before: name.endIndex) {
        let prefix = name[..<dash]
        if prefix.contains(label) {
            return String(name[name.index(after: dash)...])
        }
    }
    return name
}

let appWindowWidth: CGFloat = 1060
let appWindowHeight: CGFloat = 720

func isQuotaExhaustedError(status: Int?, error: String?) -> Bool {
    if status == 503 { return true }
    let msg = (error ?? "").lowercased()
    return msg.contains("service temporarily unavailable")
}

// MARK: - 数据模型

enum AppTab: String, CaseIterable, Identifiable {
    case bench = "检测台"
    case timeline = "时间轴"
    case keys = "账号"
    case server = "服务器"
    var id: String { rawValue }

    var icon: String {
        switch self {
        case .bench: return "checklist"
        case .timeline: return "chart.xyaxis.line"
        case .keys: return "key.horizontal"
        case .server: return "server.rack"
        }
    }
}

enum BenchLayout: String, CaseIterable {
    case grid = "卡片"
    case compact = "列表"
}

enum Phase: Equatable {
    case idle, connecting, waiting, thinking, replying, ok, quota, failed

    var running: Bool {
        switch self {
        case .connecting, .waiting, .thinking, .replying: return true
        default: return false
        }
    }
}

enum RoundState: String { case queued, waiting, streaming, done, failed }

struct FPRound: Identifiable {
    let id: Int
    var state: RoundState = .queued
    var count = 0
    var expected = 300
    var firstByte: Double?
    var error: String?
}

struct FPCandidate: Codable, Identifiable {
    let name: String
    let family: String?
    let score: Double
    let probability: Double?
    var id: String { name }
}

struct ConfiguredAccountDTO: Decodable {
    let index: Int
    let name: String
    let label: String
}

struct AccountMeta: Decodable, Identifiable, Hashable {
    let name: String
    let label: String
    let configured: Bool
    var id: String { name }
}

struct HistoryRecord: Decodable, Identifiable {
    let label: String
    let account: String
    let ok: Bool
    let status: Int?
    let error: String?
    let model: String?
    let effort: String?
    let first_token: Double?
    let total: Double?
    let input: Int?
    let cached: Int?
    let output: Int?
    let reasoning: Int?
    let reply: String?
    let time: String
    var mark: String?

    var recordKey: String { "\(time)|\(account)" }
    var id: String { recordKey }
    var date: Date? { parseISO(time) }
    var isQuotaExhausted: Bool { !ok && isQuotaExhaustedError(status: status, error: error) }

    enum VisualStatus: String {
        case normal = "正常"
        case abnormal = "异常"
        case unmarked = "未标"

        var color: Color {
            switch self {
            case .normal: return .green
            case .abnormal: return .red
            case .unmarked: return .secondary
            }
        }
    }

    var visualStatus: VisualStatus {
        guard ok else { return .unmarked }
        if mark == "正常" { return .normal }
        if mark == "异常" { return .abnormal }
        return .unmarked
    }
}

struct FPHistoryRecord: Decodable, Identifiable {
    let time: String
    let built_at: String?
    let account: String
    let label: String?
    let model: String?
    let prediction: String?
    let family: String?
    let probability: Double?
    let decision: String?
    let match: Bool?
    let candidates: [FPCandidate]?
    let error: String?
    let attempts: Int?
    let total: Double?
    let warning: String?

    var recordKey: String { "fp|\(time)|\(account)" }
    var id: String { recordKey }
    var date: Date? { parseISO(time) }
}

struct AppDataBundle: Decodable {
    let base_url: String
    let model: String
    let effort: String
    let fingerprint_model: String
    let configured_accounts: [ConfiguredAccountDTO]
    let all_accounts: [AccountMeta]
    let history: [HistoryRecord]
    let fingerprints: [FPHistoryRecord]
}

struct KeyEntry: Codable, Identifiable {
    var id = UUID()
    var label: String
    var name: String
    var api_key: String

    enum CodingKeys: String, CodingKey { case label, name, api_key }
}

struct AccountsInfo: Decodable {
    let base_url: String
    let accounts: [KeyEntry]
    var model: String?
    var effort: String?
    var fingerprint_model: String?
}

/// 检测台上每个已配置账号的综合卡片状态（包含 Ciallo 实时/最新状态 + 指纹实时/最新状态）。
struct AccountCardState: Identifiable {
    let id: Int  // 对应 ciallo.config.json 中的下标
    let name: String
    let label: String

    // Ciallo 状态
    var phase: Phase = .idle
    var isHistoricalCiallo = false
    var startedAt = Date()
    var reply = ""
    var error: String?
    var status: Int?
    var model = ""
    var firstToken: Double?
    var total: Double?
    var input: Int?
    var cached: Int?
    var output: Int?
    var reasoning: Int?
    var time: String?
    var mark: String?
    var autoMarked = false

    // 指纹状态
    var fpRunning = false
    var fpStartedInSession = false
    var fpRounds: [FPRound] = (0..<3).map { FPRound(id: $0) }
    var fpPrediction: String?
    var fpProbability: Double?
    var fpMatch: Bool?
    var fpConfiguredModel: String?
    var fpCandidates: [FPCandidate] = []
    var fpError: String?
    var fpWarning: String?
    var fpTotal: Double?
    var fpTime: String?

    var hasAbnormalOrFailure: Bool {
        if phase == .failed { return true }
        if mark == "异常" { return true }
        if fpMatch == false { return true }
        if fpError != nil && fpPrediction == nil { return true }
        return false
    }

    mutating func applyLatestCiallo(_ r: HistoryRecord) {
        guard !phase.running else { return }
        if r.isQuotaExhausted {
            phase = .quota
        } else {
            phase = r.ok ? .ok : .failed
        }
        isHistoricalCiallo = true
        reply = r.reply ?? ""
        error = r.error
        status = r.status
        model = r.model ?? ""
        firstToken = r.first_token
        total = r.total
        input = r.input
        cached = r.cached
        output = r.output
        reasoning = r.reasoning
        time = r.time
        mark = r.mark
        autoMarked = false
    }

    mutating func applyLatestFP(_ r: FPHistoryRecord) {
        guard !fpRunning else { return }
        fpPrediction = r.prediction
        fpProbability = r.probability
        fpMatch = r.match
        fpConfiguredModel = r.model
        fpCandidates = r.candidates ?? []
        fpError = r.error
        fpWarning = r.warning
        fpTotal = r.total
        fpTime = r.time
    }
}

// MARK: - 全局状态 Store

final class AppStore: ObservableObject {
    @Published var activeTab: AppTab = .bench
    @Published var benchLayout: BenchLayout = .grid

    @Published var baseURL = ""
    @Published var cialloModel = "gpt-6.2-sol"
    @Published var cialloEffort = "medium"
    @Published var fpModel = "gpt-6.2-sol"

    @Published var cards: [AccountCardState] = []
    @Published var selectedNames: Set<String> = []
    @Published var allAccounts: [AccountMeta] = []
    @Published var history: [HistoryRecord] = []         // 按时间升序（旧 -> 新）
    @Published var fingerprints: [FPHistoryRecord] = []  // 按时间升序（旧 -> 新）

    @Published var cialloActiveRuns = 0
    @Published var fpActiveRuns = 0
    @Published var fpGlobalStatus: String?
    @Published var fpBuiltAt: String?
    @Published var fpGlobalWarning: String?

    @Published var fatalMessage: String?
    @Published var toastMessage: String?
    @Published var initialLoading = true
    @Published var installingFP = false
    /// 服务器页上正在开通检测 Key 的账号。
    @Published var preparing: Set<Int> = []

    private let selectedDefaultsKey = "ciallo.selectedAccountNames.v2"
    private let knownDefaultsKey = "ciallo.knownAccountNames.v2"

    var anyRunning: Bool { cialloActiveRuns > 0 || fpActiveRuns > 0 }

    var selectedCards: [AccountCardState] {
        cards.filter { selectedNames.contains($0.name) }
    }

    var runnableCialloIndexes: [Int] {
        cards.filter { selectedNames.contains($0.name) && !$0.phase.running }.map(\.id)
    }

    var runnableFPIndexes: [Int] {
        cards.filter { selectedNames.contains($0.name) && !$0.fpRunning }.map(\.id)
    }

    // MARK: 勾选控制

    func isSelected(_ name: String) -> Bool {
        selectedNames.contains(name)
    }

    func toggleSelection(_ name: String) {
        if selectedNames.contains(name) {
            selectedNames.remove(name)
        } else {
            selectedNames.insert(name)
        }
        persistSelection()
    }

    func selectAll() {
        selectedNames = Set(cards.map(\.name))
        persistSelection()
    }

    func clearSelection() {
        selectedNames.removeAll()
        persistSelection()
    }

    func invertSelection() {
        let all = Set(cards.map(\.name))
        selectedNames = all.subtracting(selectedNames)
        persistSelection()
    }

    func selectAbnormalOrFailed() {
        let targets = Set(cards.filter(\.hasAbnormalOrFailure).map(\.name))
        if targets.isEmpty {
            showToast("当前没有上次异常或失败的账号")
        } else {
            selectedNames = targets
            persistSelection()
            showToast("已选中 \(targets.count) 个上次异常/失败账号")
        }
    }

    private func restoreOrInitSelection(configuredNames: [String]) {
        let defaults = UserDefaults.standard
        let savedSelected = defaults.stringArray(forKey: selectedDefaultsKey)
        let savedKnown = Set(defaults.stringArray(forKey: knownDefaultsKey) ?? [])

        if let savedSelected {
            var next = Set(savedSelected).intersection(configuredNames)
            // 新增的 Key 默认勾选
            for name in configuredNames where !savedKnown.contains(name) {
                next.insert(name)
            }
            selectedNames = next
        } else {
            selectedNames = Set(configuredNames)
        }
        persistSelection(knownNames: configuredNames)
    }

    private func persistSelection(knownNames: [String]? = nil) {
        let defaults = UserDefaults.standard
        defaults.set(Array(selectedNames), forKey: selectedDefaultsKey)
        let known = knownNames ?? cards.map(\.name)
        if !known.isEmpty {
            var merged = Set(defaults.stringArray(forKey: knownDefaultsKey) ?? [])
            merged.formUnion(known)
            defaults.set(Array(merged), forKey: knownDefaultsKey)
        }
    }

    func showToast(_ text: String, seconds: Double = 2.6) {
        toastMessage = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.toastMessage == text { self?.toastMessage = nil }
        }
    }

    // MARK: 本地只读加载（零网络请求）

    func loadLocalBundle(preserveSelection: Bool = true) {
        DispatchQueue.global(qos: .userInitiated).async {
            let (data, err, _) = runPython(["--app-data-json"])
            let bundle = try? JSONDecoder().decode(AppDataBundle.self, from: data)
            DispatchQueue.main.async {
                self.initialLoading = false
                guard let bundle else {
                    self.fatalMessage = "读取本地数据失败：\(err.trimmingCharacters(in: .whitespacesAndNewlines))"
                    return
                }
                self.applyBundle(bundle, preserveSelection: preserveSelection)
            }
        }
    }

    fileprivate func applyBundle(_ bundle: AppDataBundle, preserveSelection: Bool) {
        baseURL = bundle.base_url
        cialloModel = bundle.model
        cialloEffort = bundle.effort
        fpModel = bundle.fingerprint_model
        allAccounts = bundle.all_accounts
        history = bundle.history
        fingerprints = bundle.fingerprints

        if bundle.configured_accounts.isEmpty {
            fatalMessage = "还没有配置 API Key：到「服务器」页点某个账号的检测会自动开通，也可以到「账号」页手动添加。"
        } else {
            fatalMessage = nil
        }

        // 计算每个账号最新的 Ciallo 与指纹记录（跳过额度不足，保留最近一次真实响应）
        var latestCialloByAccount: [String: HistoryRecord] = [:]
        for r in bundle.history where !r.isQuotaExhausted {
            latestCialloByAccount[r.account] = r
        }
        var latestFPByAccount: [String: FPHistoryRecord] = [:]
        for r in bundle.fingerprints {
            latestFPByAccount[r.account] = r
        }

        let existingByName = Dictionary(uniqueKeysWithValues: cards.map { ($0.name, $0) })
        var nextCards: [AccountCardState] = []
        for acc in bundle.configured_accounts {
            var card: AccountCardState
            if let old = existingByName[acc.name] {
                card = AccountCardState(
                    id: acc.index,
                    name: acc.name,
                    label: acc.label,
                    phase: old.phase,
                    isHistoricalCiallo: old.isHistoricalCiallo,
                    startedAt: old.startedAt,
                    reply: old.reply,
                    error: old.error,
                    status: old.status,
                    model: old.model,
                    firstToken: old.firstToken,
                    total: old.total,
                    input: old.input,
                    cached: old.cached,
                    output: old.output,
                    reasoning: old.reasoning,
                    time: old.time,
                    mark: old.mark,
                    autoMarked: old.autoMarked,
                    fpRunning: old.fpRunning,
                    fpStartedInSession: old.fpStartedInSession,
                    fpRounds: old.fpRounds,
                    fpPrediction: old.fpPrediction,
                    fpProbability: old.fpProbability,
                    fpMatch: old.fpMatch,
                    fpConfiguredModel: old.fpConfiguredModel,
                    fpCandidates: old.fpCandidates,
                    fpError: old.fpError,
                    fpWarning: old.fpWarning,
                    fpTotal: old.fpTotal,
                    fpTime: old.fpTime
                )
            } else {
                card = AccountCardState(id: acc.index, name: acc.name, label: acc.label)
            }
            if let latestC = latestCialloByAccount[acc.name], !card.phase.running {
                // 如果刚刚在本轮会话跑完的记录时间和本地最新一致，保留 autoMarked 提示
                let keepAuto = (!card.isHistoricalCiallo && card.time == latestC.time) ? card.autoMarked : false
                card.applyLatestCiallo(latestC)
                if keepAuto {
                    card.isHistoricalCiallo = false
                    card.autoMarked = true
                }
            }
            if let latestF = latestFPByAccount[acc.name], !card.fpRunning {
                card.applyLatestFP(latestF)
            }
            nextCards.append(card)
        }
        cards = nextCards

        let configuredNames = bundle.configured_accounts.map(\.name)
        if preserveSelection && !selectedNames.isEmpty {
            restoreOrInitSelection(configuredNames: configuredNames)
        } else {
            restoreOrInitSelection(configuredNames: configuredNames)
        }
    }

    // MARK: Ciallo 检测（仅跑显式指定的 indexes，绝不空参数误测全部）

    func runSelectedCiallo() {
        runCiallo(indexes: runnableCialloIndexes)
    }

    func runCiallo(indexes rawIndexes: [Int]) {
        let targets = rawIndexes.filter { idx in
            guard let c = cards.first(where: { $0.id == idx }) else { return false }
            return !c.phase.running
        }
        guard !targets.isEmpty else { return }

        fatalMessage = nil
        let now = Date()
        for idx in targets {
            if let i = cards.firstIndex(where: { $0.id == idx }) {
                cards[i].phase = .connecting
                cards[i].isHistoricalCiallo = false
                cards[i].startedAt = now
                cards[i].reply = ""
                cards[i].error = nil
                cards[i].status = nil
                cards[i].firstToken = nil
                cards[i].total = nil
                cards[i].input = nil
                cards[i].cached = nil
                cards[i].output = nil
                cards[i].reasoning = nil
                cards[i].time = nil
                cards[i].mark = nil
                cards[i].autoMarked = false
            }
        }
        cialloActiveRuns += 1

        let args = ["--events"] + targets.map(String.init)
        let p = pythonProcess(args)
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
        } catch {
            finishCiallo(targets: Set(targets), stderr: "无法运行 python3：\(error.localizedDescription)")
            return
        }

        let targetSet = Set(targets)
        DispatchQueue.global(qos: .userInitiated).async {
            let reader = out.fileHandleForReading
            var buffer = Data()
            func emit(_ line: Data) {
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    DispatchQueue.main.async { self.handleCialloEvent(obj, targets: targetSet) }
                }
            }
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    emit(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
            if !buffer.isEmpty { emit(buffer) }
            let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            DispatchQueue.main.async { self.finishCiallo(targets: targetSet, stderr: errText) }
        }
    }

    private func handleCialloEvent(_ e: [String: Any], targets: Set<Int>) {
        let type = e["type"] as? String ?? ""
        if type == "start" {
            if let m = e["model"] as? String { cialloModel = m }
            if let ef = e["effort"] as? String { cialloEffort = ef }
            return
        }
        if type == "fatal" {
            let message = e["message"] as? String ?? "未知错误"
            for i in cards.indices where targets.contains(cards[i].id) && cards[i].phase.running {
                cards[i].phase = .failed
                cards[i].error = message
            }
            return
        }
        guard let index = e["index"] as? Int,
              targets.contains(index),
              let i = cards.firstIndex(where: { $0.id == index }) else { return }

        switch type {
        case "connected":
            cards[i].phase = .waiting
        case "thinking":
            if cards[i].phase != .replying { cards[i].phase = .thinking }
        case "first_token":
            cards[i].phase = .replying
            cards[i].firstToken = e["elapsed"] as? Double
        case "delta":
            cards[i].phase = .replying
            cards[i].reply += e["text"] as? String ?? ""
        case "result":
            guard let r = e["record"] as? [String: Any] else { return }
            let ok = r["ok"] as? Bool ?? false
            let status = r["status"] as? Int
            let errText = r["error"] as? String
            if ok {
                cards[i].phase = .ok
            } else if isQuotaExhaustedError(status: status, error: errText) {
                cards[i].phase = .quota
            } else {
                cards[i].phase = .failed
            }
            cards[i].isHistoricalCiallo = false
            cards[i].reply = r["reply"] as? String ?? cards[i].reply
            cards[i].error = errText
            cards[i].status = status
            cards[i].model = r["model"] as? String ?? ""
            cards[i].firstToken = r["first_token"] as? Double
            cards[i].total = r["total"] as? Double
            cards[i].input = r["input"] as? Int
            cards[i].cached = r["cached"] as? Int
            cards[i].output = r["output"] as? Int
            cards[i].reasoning = r["reasoning"] as? Int
            cards[i].time = r["time"] as? String
            cards[i].mark = r["mark"] as? String
            cards[i].autoMarked = cards[i].mark != nil
        default:
            break
        }
    }

    private func finishCiallo(targets: Set<Int>, stderr: String) {
        cialloActiveRuns = max(0, cialloActiveRuns - 1)
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        for i in cards.indices where targets.contains(cards[i].id) && cards[i].phase.running {
            cards[i].phase = .failed
            cards[i].error = "检测脚本意外退出。" + (detail.isEmpty ? "" : "\n\(detail)")
        }
        // 同步本地最新 JSONL 到时间轴与统计
        loadLocalBundle(preserveSelection: true)
    }

    // MARK: 指纹检测（仅跑显式指定的 indexes）

    func runSelectedFingerprint() {
        runFingerprint(indexes: runnableFPIndexes)
    }

    func runFingerprint(indexes rawIndexes: [Int]) {
        if !FileManager.default.fileExists(atPath: venvPython()) {
            fatalMessage = "还没有安装指纹检测环境（独立的 Python 3.12 + lmfpd，需要先装好 uv）。"
            return
        }
        let targets = rawIndexes.filter { idx in
            guard let c = cards.first(where: { $0.id == idx }) else { return false }
            return !c.fpRunning
        }
        guard !targets.isEmpty else { return }

        fatalMessage = nil
        for idx in targets {
            if let i = cards.firstIndex(where: { $0.id == idx }) {
                cards[i].fpRunning = true
                cards[i].fpStartedInSession = true
                cards[i].fpRounds = (0..<3).map { FPRound(id: $0) }
                cards[i].fpPrediction = nil
                cards[i].fpProbability = nil
                cards[i].fpMatch = nil
                cards[i].fpCandidates = []
                cards[i].fpError = nil
                cards[i].fpWarning = nil
                cards[i].fpTotal = nil
            }
        }
        fpActiveRuns += 1
        fpGlobalStatus = "正在准备指纹参考库…"

        let args = ["--events"] + targets.map(String.init)
        let p = pythonProcess(args, executable: venvPython(), script: fingerprintScript())
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        do {
            try p.run()
        } catch {
            finishFingerprint(targets: Set(targets), stderr: "无法启动指纹检测：\(error.localizedDescription)")
            return
        }

        let targetSet = Set(targets)
        DispatchQueue.global(qos: .userInitiated).async {
            let reader = out.fileHandleForReading
            var buffer = Data()
            func emit(_ line: Data) {
                if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                    DispatchQueue.main.async { self.handleFPEvent(obj, targets: targetSet) }
                }
            }
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let nl = buffer.firstIndex(of: 0x0A) {
                    emit(buffer[buffer.startIndex..<nl])
                    buffer.removeSubrange(buffer.startIndex...nl)
                }
            }
            if !buffer.isEmpty { emit(buffer) }
            let errText = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            DispatchQueue.main.async { self.finishFingerprint(targets: targetSet, stderr: errText) }
        }
    }

    private func handleFPEvent(_ e: [String: Any], targets: Set<Int>) {
        let type = e["type"] as? String ?? ""
        switch type {
        case "start":
            if let m = e["model"] as? String { fpModel = m }
            return
        case "status":
            fpGlobalStatus = e["message"] as? String
            return
        case "ready":
            fpBuiltAt = (e["built_at"] as? String).map { String($0.prefix(10)) }
            fpGlobalWarning = e["warning"] as? String
            fpGlobalStatus = nil
            return
        case "fatal":
            let message = e["message"] as? String ?? "未知错误"
            for i in cards.indices where targets.contains(cards[i].id) && cards[i].fpRunning {
                cards[i].fpRunning = false
                cards[i].fpError = message
            }
            return
        default:
            break
        }

        guard let index = e["index"] as? Int,
              targets.contains(index),
              let i = cards.firstIndex(where: { $0.id == index }) else { return }

        if type == "sample", let r = e["round"] as? Int, r >= 0, r < cards[i].fpRounds.count {
            var round = cards[i].fpRounds[r]
            round.expected = e["expected"] as? Int ?? round.expected
            round.count = e["count"] as? Int ?? round.count
            round.firstByte = (e["first_byte_ms"] as? Double).map { $0 / 1000.0 }
            round.error = e["error"] as? String
            switch e["state"] as? String {
            case "waiting": round.state = .waiting
            case "streaming": round.state = .streaming
            case "complete", "truncated": round.state = .done
            case "failed": round.state = .failed
            default: round.state = .queued
            }
            cards[i].fpRounds[r] = round
        } else if type == "result", let rec = e["record"] as? [String: Any] {
            cards[i].fpRunning = false
            cards[i].fpPrediction = rec["prediction"] as? String
            cards[i].fpProbability = rec["probability"] as? Double
            cards[i].fpMatch = rec["match"] as? Bool
            cards[i].fpConfiguredModel = rec["model"] as? String ?? fpModel
            cards[i].fpTotal = rec["total"] as? Double
            cards[i].fpTime = rec["time"] as? String
            cards[i].fpCandidates = (rec["candidates"] as? [[String: Any]] ?? []).map {
                FPCandidate(
                    name: $0["name"] as? String ?? "",
                    family: $0["family"] as? String,
                    score: $0["score"] as? Double ?? 0,
                    probability: $0["probability"] as? Double
                )
            }
            if cards[i].fpPrediction == nil {
                cards[i].fpError = rec["error"] as? String ?? "没有得出结果"
            }
        }
    }

    private func finishFingerprint(targets: Set<Int>, stderr: String) {
        fpActiveRuns = max(0, fpActiveRuns - 1)
        if fpActiveRuns == 0 { fpGlobalStatus = nil }
        let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        for i in cards.indices where targets.contains(cards[i].id) && cards[i].fpRunning {
            cards[i].fpRunning = false
            cards[i].fpError = "指纹检测脚本意外退出。" + (detail.isEmpty ? "" : "\n\(detail)")
        }
        loadLocalBundle(preserveSelection: true)
    }

    // MARK: 人工标记（检测台与时间轴统计双向实时同步）

    func updateMark(time: String, account: String, value: String?) {
        for i in cards.indices where cards[i].name == account && cards[i].time == time {
            cards[i].mark = value
            cards[i].autoMarked = false
        }
        for i in history.indices where history[i].account == account && history[i].time == time {
            history[i].mark = value
        }
        DispatchQueue.global(qos: .utility).async {
            runPython(["--mark", time, account, value ?? "清除"])
        }
    }

    func exportCSV() {
        DispatchQueue.global(qos: .userInitiated).async {
            let (_, _, code) = runPython(["--export"])
            DispatchQueue.main.async {
                if code == 0 { self.showToast("已导出并打开 history.csv") }
            }
        }
    }
}

// MARK: - 通用小组件

struct MarkButtons: View {
    let mark: String?
    let compact: Bool
    let onMark: (String?) -> Void

    init(mark: String?, compact: Bool = false, onMark: @escaping (String?) -> Void) {
        self.mark = mark
        self.compact = compact
        self.onMark = onMark
    }

    var body: some View {
        HStack(spacing: 5) {
            ForEach(markValues, id: \.self) { v in
                let on = mark == v
                let c: Color = v == "正常" ? .green : .red
                Button { onMark(on ? nil : v) } label: {
                    Text(v)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, compact ? 8 : 10)
                        .padding(.vertical, compact ? 2 : 3)
                        .foregroundStyle(on ? Color.white : c)
                        .background(Capsule().fill(on ? c : c.opacity(0.13)))
                }
                .buttonStyle(.plain)
                .help(on ? "再次点击清除标记" : "标记为「\(v)」")
            }
        }
    }
}

struct MetricPill: View {
    let title: String
    let value: String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(.callout, design: .rounded).weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.045)))
    }
}

// MARK: - 主窗口容器

struct MainWindowView: View {
    @EnvironmentObject var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            topNavigationBar
            Divider()
            if let fatal = store.fatalMessage, store.activeTab != .server {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    Text(fatal).foregroundStyle(.red).textSelection(.enabled)
                    Spacer()
                    if fatal.contains("指纹检测环境") {
                        Button(store.installingFP ? "安装中…" : "安装指纹环境") { store.installFingerprintEnv() }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .disabled(store.installingFP)
                    } else if store.cards.isEmpty && store.activeTab != .keys && store.activeTab != .server {
                        Button("去管理账号") { store.activeTab = .keys }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.red.opacity(0.08))
                Divider()
            }
            Group {
                if store.activeTab == .server {
                    ServerPage()
                } else if store.initialLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    switch store.activeTab {
                    case .bench:
                        BenchView()
                    case .timeline:
                        TimelineStatsView()
                    case .keys:
                        KeysManageView()
                    case .server:
                        ServerPage()
                    }
                }
            }
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .frame(width: appWindowWidth, height: appWindowHeight)
        .overlay(alignment: .bottom) {
            if let toast = store.toastMessage {
                Text(toast)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().stroke(Color.primary.opacity(0.1)))
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
                    .padding(.bottom, 18)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.18), value: store.toastMessage)
        .onAppear {
            if store.initialLoading {
                store.loadLocalBundle(preserveSelection: false)
            }
        }
    }

    private var topNavigationBar: some View {
        HStack(spacing: 16) {
            HStack(spacing: 8) {
                Text("Ciallo").font(.title3.weight(.semibold))
                if store.anyRunning {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("检测中")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.orange)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.orange.opacity(0.14)))
                }
            }

            Spacer()

            HStack(spacing: 4) {
                ForEach(AppTab.allCases) { tab in
                    let active = store.activeTab == tab
                    Button {
                        store.activeTab = tab
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                            Text(tab.rawValue)
                            if tab == .keys && !store.cards.isEmpty {
                                Text("\(store.cards.count)")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Capsule().fill(active ? Color.white.opacity(0.24) : Color.primary.opacity(0.08)))
                            }
                        }
                        .font(.callout.weight(active ? .semibold : .regular))
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8)
                                .fill(active ? Color.accentColor : Color.clear)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.06)))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }
}

// MARK: - 视图 1：检测台（统一勾选 + 双按钮触发 Ciallo / 指纹）

struct BenchView: View {
    @EnvironmentObject var store: AppStore

    private var allChecked: Bool {
        !store.cards.isEmpty && store.selectedNames.count == store.cards.count
    }

    var body: some View {
        VStack(spacing: 0) {
            benchActionToolbar
            if store.fpGlobalStatus != nil || store.fpGlobalWarning != nil {
                fpGlobalBanner
            }
            Divider()

            if store.cards.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "key.slash").font(.system(size: 36)).foregroundStyle(.secondary)
                    Text("当前没有可测试的账号").font(.headline)
                    Button("前往账号管理添加 Key") { store.activeTab = .keys }
                        .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    if store.benchLayout == .grid {
                        LazyVGrid(
                            columns: [
                                GridItem(.flexible(), spacing: 14),
                                GridItem(.flexible(), spacing: 14)
                            ],
                            alignment: .leading,
                            spacing: 14
                        ) {
                            ForEach(store.cards) { card in
                                BenchAccountCardView(card: card)
                            }
                        }
                        .padding(18)
                    } else {
                        LazyVStack(spacing: 8) {
                            ForEach(store.cards) { card in
                                BenchCompactRowView(card: card)
                            }
                        }
                        .padding(18)
                    }
                }
            }
        }
    }

    private var benchActionToolbar: some View {
        let selectedCount = store.selectedCards.count
        return HStack(spacing: 10) {
            Button {
                if allChecked { store.clearSelection() } else { store.selectAll() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: allChecked ? "checkmark.square.fill" : (selectedCount > 0 ? "minus.square.fill" : "square"))
                        .foregroundStyle(selectedCount > 0 ? Color.accentColor : Color.secondary)
                    Text("已选 \(selectedCount)/\(store.cards.count)")
                        .font(.callout.weight(.semibold))
                        .monospacedDigit()
                }
            }
            .buttonStyle(.plain)

            Divider().frame(height: 16)

            Group {
                Button("全选") { store.selectAll() }
                    .disabled(allChecked)
                Button("反选") { store.invertSelection() }
                    .disabled(store.cards.isEmpty)
                Button("异常") { store.selectAbnormalOrFailed() }
                    .disabled(store.cards.isEmpty)
                Button("清空") { store.clearSelection() }
                    .disabled(selectedCount == 0)
            }
            .controlSize(.small)
            .buttonStyle(.bordered)

            Spacer()

            Picker("", selection: $store.benchLayout) {
                Image(systemName: "square.grid.2x2").tag(BenchLayout.grid).help("双列卡片视图")
                Image(systemName: "list.bullet").tag(BenchLayout.compact).help("紧凑列表视图")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 72)

            Button {
                store.runSelectedFingerprint()
            } label: {
                Label("指纹检测 (\(selectedCount))", systemImage: "touchid")
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .buttonStyle(.bordered)
            .tint(.indigo)
            .disabled(store.runnableFPIndexes.isEmpty)
            .help("对勾选的账号并发执行 3 轮指纹检测 (⇧⌘R)")

            Button {
                store.runSelectedCiallo()
            } label: {
                Label("Ciallo 检测 (\(selectedCount))", systemImage: "paperplane.fill")
            }
            .keyboardShortcut("r", modifiers: [.command])
            .buttonStyle(.borderedProminent)
            .disabled(store.runnableCialloIndexes.isEmpty)
            .help("对勾选的账号并发发送 Ciallo 检测 (⌘R)")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .background(Color.primary.opacity(0.02))
    }

    private var fpGlobalBanner: some View {
        HStack(spacing: 10) {
            if let s = store.fpGlobalStatus {
                ProgressView().controlSize(.mini)
                Text(s)
            }
            if let w = store.fpGlobalWarning {
                Label(w, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(Color.indigo.opacity(0.05))
    }
}

struct BenchAccountCardView: View {
    @EnvironmentObject var store: AppStore
    let card: AccountCardState
    @State private var showFPCandidates = false

    private var selected: Bool { store.isSelected(card.name) }
    private var subtitle: String { shortAccountSubtitle(label: card.label, name: card.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            // 顶部标题与勾选框
            HStack(alignment: .center, spacing: 10) {
                Button {
                    store.toggleSelection(card.name)
                } label: {
                    HStack(alignment: .center, spacing: 8) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.title3)
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.6))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(card.label).font(.title3.bold()).foregroundStyle(.primary)
                            if !subtitle.isEmpty {
                                Text(subtitle)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(card.name)

                Spacer()

                cialloBadge

                HStack(spacing: 4) {
                    Button {
                        store.runCiallo(indexes: [card.id])
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(card.phase.running)
                    .help("仅重测此账号的 Ciallo")

                    Button {
                        store.runFingerprint(indexes: [card.id])
                    } label: {
                        Image(systemName: "touchid")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(card.fpRunning)
                    .help("仅重测此账号的模型指纹")
                }
            }

            // 指标栏
            HStack(spacing: 6) {
                MetricPill(title: "首字", value: secText(card.firstToken))
                if card.phase.running {
                    TimelineView(.periodic(from: .now, by: 0.1)) { ctx in
                        MetricPill(title: "耗时", value: secText(ctx.date.timeIntervalSince(card.startedAt)))
                    }
                } else {
                    MetricPill(title: "总耗时", value: secText(card.total))
                }
                MetricPill(
                    title: "输入(缓存)",
                    value: card.input == nil ? "—" : "\(compactNumText(card.input))(\(compactNumText(card.cached)))"
                )
                MetricPill(
                    title: "输出(思考)",
                    value: card.output == nil ? "—" : "\(numText(card.output))(\(numText(card.reasoning)))"
                )
            }

            // 回复内容框
            VStack(alignment: .leading, spacing: 6) {
                ScrollView {
                    cialloReplyContent
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 74, maxHeight: 112)
                .background(RoundedRectangle(cornerRadius: 9).fill(Color.primary.opacity(0.04)))

                // 时间戳与人工标记行
                if let t = card.time, !card.phase.running {
                    HStack(spacing: 8) {
                        Text("\(stampText(t, format: "MM-dd HH:mm")) · \(relativeTimeText(parseISO(t)))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if card.phase == .ok {
                            MarkButtons(mark: card.mark, compact: true) { v in
                                store.updateMark(time: t, account: card.name, value: v)
                            }
                        }
                    }
                }
            }

            Divider()

            // 指纹状态区（常驻底部）
            fingerprintSection
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 13)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 13)
                .stroke(
                    selected ? Color.accentColor.opacity(0.55) : Color.primary.opacity(0.09),
                    lineWidth: selected ? 1.5 : 1
                )
        )
    }

    @ViewBuilder private var cialloBadge: some View {
        let (title, color): (String, Color) = {
            switch card.phase {
            case .idle:
                return ("未检测", .secondary)
            case .connecting:
                return ("连接中", .orange)
            case .waiting:
                return ("等待回复", .orange)
            case .thinking:
                return ("思考中", .orange)
            case .replying:
                return ("回复中", .orange)
            case .quota:
                return ("额度不足", .secondary)
            case .failed:
                return ("请求失败", .red)
            case .ok:
                if card.mark == "异常" { return ("异常", .red) }
                if card.mark == "正常" { return ("正常", .green) }
                return ("未标", .secondary)
            }
        }()
        HStack(spacing: 5) {
            if card.phase.running { ProgressView().controlSize(.mini) }
            Text(title).font(.caption.weight(.semibold))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 9)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.13)))
    }

    @ViewBuilder private var cialloReplyContent: some View {
        switch card.phase {
        case .idle:
            Text("未检测").font(.callout).foregroundStyle(.secondary)
        case .connecting:
            Text("连接中…").font(.callout).foregroundStyle(.secondary)
        case .waiting:
            Text("等待回复…").font(.callout).foregroundStyle(.secondary)
        case .thinking:
            Text("思考中…").font(.callout).foregroundStyle(.secondary)
        case .replying, .ok:
            Text(card.reply.isEmpty ? "（无文字输出）" : card.reply)
                .font(.body)
                .textSelection(.enabled)
        case .quota:
            Text("额度不足").font(.callout).foregroundStyle(.secondary)
        case .failed:
            VStack(alignment: .leading, spacing: 4) {
                if let s = card.status, s != 200 {
                    Text("HTTP \(s)").font(.callout.bold())
                }
                Text(card.error ?? "未知错误").font(.callout).textSelection(.enabled)
                if !card.reply.isEmpty {
                    Text("部分输出：\(card.reply)").font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            .foregroundStyle(.red)
        }
    }

    @ViewBuilder private var fingerprintSection: some View {
        if card.fpRunning {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    ProgressView().controlSize(.mini)
                    Text("指纹检测中")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.indigo)
                    Spacer()
                }
                ForEach(card.fpRounds) { r in
                    FPRoundInlineRow(r: r)
                }
            }
        } else if let pred = card.fpPrediction {
            let match = card.fpMatch ?? false
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: match ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(match ? .green : .orange)
                    Text("指纹：\(pred)")
                        .font(.caption.weight(.semibold))
                        .textSelection(.enabled)
                    if let prob = card.fpProbability {
                        Text(String(format: "%.0f%%", prob * 100))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Text(match ? "一致" : "不一致")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .foregroundStyle(match ? .green : .orange)
                        .background(Capsule().fill((match ? Color.green : Color.orange).opacity(0.13)))
                    if let w = card.fpWarning {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(.yellow)
                            .help(w)
                    }
                    Spacer()
                    if let t = card.fpTime {
                        Text(stampText(t, format: "MM-dd HH:mm"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    if !card.fpCandidates.isEmpty {
                        Button {
                            showFPCandidates.toggle()
                        } label: {
                            Image(systemName: showFPCandidates ? "chevron.up" : "chevron.down")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                        .help("展开/收起候选模型得分")
                    }
                }
                if showFPCandidates {
                    let top = max(card.fpCandidates.first?.score ?? 1, 0.0001)
                    VStack(spacing: 4) {
                        ForEach(Array(card.fpCandidates.prefix(3).enumerated()), id: \.offset) { idx, c in
                            HStack(spacing: 6) {
                                Text("\(idx + 1). \(c.name)")
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .frame(width: 135, alignment: .leading)
                                GeometryReader { g in
                                    Capsule().fill(Color.primary.opacity(0.08))
                                        .overlay(alignment: .leading) {
                                            Capsule()
                                                .fill(idx == 0 ? Color.indigo : Color.secondary.opacity(0.45))
                                                .frame(width: g.size.width * max(0, min(1, c.score / top)))
                                        }
                                }
                                .frame(height: 5)
                                Text(String(format: "%.2f", c.score))
                                    .font(.caption2)
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
        } else if let err = card.fpError {
            HStack(spacing: 6) {
                Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
                Text("指纹失败：\(err)").font(.caption).foregroundStyle(.red).lineLimit(1).help(err)
                Spacer()
            }
        } else if let w = card.fpWarning {
            HStack(spacing: 6) {
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                Text(w).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
        } else {
            HStack(spacing: 6) {
                Image(systemName: "touchid").foregroundStyle(.tertiary)
                Text("未测指纹").font(.caption).foregroundStyle(.tertiary)
                Spacer()
            }
        }
    }
}

struct FPRoundInlineRow: View {
    let r: FPRound

    var body: some View {
        HStack(spacing: 6) {
            Text("第\(r.id + 1)题").font(.caption2).foregroundStyle(.secondary).frame(width: 36, alignment: .leading)
            switch r.state {
            case .queued:
                Text("排队中").font(.caption2).foregroundStyle(.secondary)
                Spacer()
            case .waiting:
                ProgressView().controlSize(.mini)
                Text("等待首字…").font(.caption2).foregroundStyle(.secondary)
                Spacer()
            case .streaming:
                ProgressView(value: Double(min(r.count, r.expected)), total: Double(max(r.expected, 1)))
                    .controlSize(.small)
                Text("\(r.count)/\(r.expected)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
            case .done:
                Image(systemName: "checkmark.circle.fill").font(.caption2).foregroundStyle(.green)
                Text("\(r.count) 个数 · 首字 \(secText(r.firstByte))").font(.caption2).foregroundStyle(.secondary)
                Spacer()
            case .failed:
                Image(systemName: "xmark.circle.fill").font(.caption2).foregroundStyle(.red)
                Text(r.error ?? "失败").font(.caption2).foregroundStyle(.red).lineLimit(1)
                Spacer()
            }
        }
    }
}

struct BenchCompactRowView: View {
    @EnvironmentObject var store: AppStore
    let card: AccountCardState

    private var selected: Bool { store.isSelected(card.name) }
    private var subtitle: String { shortAccountSubtitle(label: card.label, name: card.name) }

    var body: some View {
        HStack(spacing: 12) {
            Button {
                store.toggleSelection(card.name)
            } label: {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(0.6))
            }
            .buttonStyle(.plain)

            VStack(alignment: .leading, spacing: 2) {
                Text(card.label).font(.body.weight(.semibold))
                if !subtitle.isEmpty {
                    Text(subtitle).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(width: 175, alignment: .leading)
            .help(card.name)

            Group {
                if card.phase.running {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.mini)
                        Text("检测中…").foregroundStyle(.orange)
                    }
                } else if card.phase == .quota {
                    Text("额度不足").foregroundStyle(.secondary).lineLimit(1)
                } else if card.phase == .failed {
                    Text(card.error ?? "失败").foregroundStyle(.red).lineLimit(1)
                } else if !card.reply.isEmpty {
                    Text(card.reply.replacingOccurrences(of: "\n", with: " "))
                        .lineLimit(1)
                        .textSelection(.enabled)
                } else {
                    Text("未检测").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .frame(maxWidth: .infinity, alignment: .leading)

            Text("首字 \(secText(card.firstToken)) · 思考 \(numText(card.reasoning))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .frame(width: 135, alignment: .trailing)

            if let pred = card.fpPrediction {
                let match = card.fpMatch ?? false
                HStack(spacing: 4) {
                    Image(systemName: match ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(match ? .green : .orange)
                    Text(pred).lineLimit(1)
                }
                .font(.caption)
                .frame(width: 125, alignment: .leading)
            } else if card.fpRunning {
                HStack(spacing: 4) {
                    ProgressView().controlSize(.mini)
                    Text("指纹中…").font(.caption).foregroundStyle(.indigo)
                }
                .frame(width: 125, alignment: .leading)
            } else {
                Text("无指纹").font(.caption).foregroundStyle(.tertiary).frame(width: 125, alignment: .leading)
            }

            if let t = card.time, !card.phase.running, card.phase == .ok {
                MarkButtons(mark: card.mark, compact: true) { v in
                    store.updateMark(time: t, account: card.name, value: v)
                }
            } else {
                Spacer().frame(width: 96)
            }

            HStack(spacing: 4) {
                Button { store.runCiallo(indexes: [card.id]) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.bordered).controlSize(.small).disabled(card.phase.running)
                Button { store.runFingerprint(indexes: [card.id]) } label: { Image(systemName: "touchid") }
                    .buttonStyle(.bordered).controlSize(.small).disabled(card.fpRunning)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(selected ? Color.accentColor.opacity(0.5) : Color.primary.opacity(0.08), lineWidth: 1)
        )
    }
}

// MARK: - 视图 2：时间轴与统计

enum TimeSpanPreset: String, CaseIterable, Identifiable {
    case h24 = "24小时"
    case d7 = "7天"
    case d30 = "30天"
    case all = "全部"
    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .h24: return 24 * 3600
        case .d7: return 7 * 86400
        case .d30: return 30 * 86400
        case .all: return nil
        }
    }
}

enum StatsDetailTab: String, CaseIterable, Identifiable {
    case history = "明细"
    case fingerprint = "指纹"
    case daily = "按日"
    var id: String { rawValue }
}

enum RecordStatusFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case abnormal = "异常"
    case normal = "正常"
    var id: String { rawValue }
}

enum TimelineHoverItem: Equatable {
    case ciallo(String)
    case fp(String)
}

struct TimelineStatsView: View {
    @EnvironmentObject var store: AppStore

    @AppStorage("ciallo.timeline.span.v2") private var spanPreset: TimeSpanPreset = .d7
    @AppStorage("ciallo.timeline.showFP") private var showFPOverlay = true

    @State private var windowEndOffset: TimeInterval = 0  // 0 表示右端对齐当前时刻，负数表示往历史回看
    @State private var focusedAccount: String?            // nil 表示看全部账号
    @State private var detailTab: StatsDetailTab = .history
    @State private var statusFilter: RecordStatusFilter = .all
    @State private var hoveredItem: TimelineHoverItem?
    @State private var highlightedRecordKey: String?

    private var timeBounds: (start: Date, end: Date) {
        let now = Date()
        if let span = spanPreset.seconds {
            let end = now.addingTimeInterval(windowEndOffset)
            return (end.addingTimeInterval(-span), end)
        }
        let allDates = store.history.compactMap(\.date) + store.fingerprints.compactMap(\.date)
        guard let earliest = allDates.min() else {
            return (now.addingTimeInterval(-7 * 86400), now)
        }
        let latest = max(now, allDates.max() ?? now)
        let pad = max(1800, latest.timeIntervalSince(earliest) * 0.02)
        return (earliest.addingTimeInterval(-pad), latest.addingTimeInterval(pad * 0.5))
    }

    private var historyInWindow: [HistoryRecord] {
        let b = timeBounds
        return store.history.filter { r in
            guard !r.isQuotaExhausted, let d = r.date else { return false }
            return d >= b.start && d <= b.end
        }
    }

    private var fpInWindow: [FPHistoryRecord] {
        let b = timeBounds
        return store.fingerprints.filter { r in
            guard let d = r.date else { return false }
            return d >= b.start && d <= b.end
        }
    }

    var body: some View {
        let bounds = timeBounds
        VStack(spacing: 0) {
            timelineToolbar(bounds: bounds)
            Divider()

            if store.allAccounts.isEmpty {
                Text("暂无记录")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    timelineLegendAndInspectorBar
                    MultiAccountSwimlaneView(
                        accounts: store.allAccounts,
                        allHistory: store.history,
                        fpRecords: showFPOverlay ? fpInWindow : [],
                        bounds: bounds,
                        focusedAccount: $focusedAccount,
                        hoveredItem: $hoveredItem
                    ) { clicked in
                        handleTimelineClick(clicked)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)

                Divider()

                detailSection
            }
        }
    }

    // MARK: 顶部工具栏

    private func timelineToolbar(bounds: (start: Date, end: Date)) -> some View {
        let dateFmt = spanPreset == .h24 ? "MM/dd HH:mm" : "MM/dd"
        return HStack(spacing: 10) {
            Picker("范围", selection: $spanPreset) {
                ForEach(TimeSpanPreset.allCases) { p in
                    Text(p.rawValue).tag(p)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .onChange(of: spanPreset) { _, _ in
                windowEndOffset = 0
            }

            if let span = spanPreset.seconds {
                HStack(spacing: 3) {
                    Button {
                        windowEndOffset -= span * 0.5
                    } label: {
                        Image(systemName: "chevron.left")
                    }

                    Button {
                        windowEndOffset = min(0, windowEndOffset + span * 0.5)
                    } label: {
                        Image(systemName: "chevron.right")
                    }
                    .disabled(windowEndOffset >= -1)

                    if windowEndOffset < -1 {
                        Button("今天") { windowEndOffset = 0 }
                            .font(.caption)
                    }
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }

            Text("\(formatDate(bounds.start, dateFmt)) – \(formatDate(bounds.end, dateFmt))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Spacer()

            Toggle(isOn: $showFPOverlay) {
                Text("◆ 指纹")
                    .font(.caption.weight(.medium))
            }
            .toggleStyle(.button)
            .controlSize(.small)

            Button("导出") { store.exportCSV() }
                .controlSize(.small)
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(Color.primary.opacity(0.02))
    }

    // MARK: 图例与悬停详情条

    private var timelineLegendAndInspectorBar: some View {
        HStack(spacing: 14) {
            if let hovered = hoveredItem {
                hoveredSummaryView(hovered)
            } else {
                legendDot(color: .green, text: "正常")
                legendDot(color: .red, text: "异常")
                if showFPOverlay {
                    Rectangle().fill(Color.primary.opacity(0.12)).frame(width: 1, height: 11)
                    HStack(spacing: 4) {
                        Text("◆").font(.caption2).foregroundStyle(.teal)
                        Text("一致").font(.caption).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 4) {
                        Text("▲").font(.caption2).foregroundStyle(.orange)
                        Text("不一致").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
        }
        .frame(height: 20)
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func hoveredSummaryView(_ item: TimelineHoverItem) -> some View {
        switch item {
        case .ciallo(let key):
            if let r = store.history.first(where: { $0.recordKey == key }) {
                let st = r.visualStatus
                HStack(spacing: 8) {
                    Text(stampText(r.time, format: "MM-dd HH:mm:ss"))
                        .font(.caption.bold())
                        .monospacedDigit()
                    Text(r.label)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                    Text(st.rawValue)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(st.color)
                    Text("首字 \(secText(r.first_token)) · 总计 \(secText(r.total)) · 思考 \(numText(r.reasoning))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Text(
                        r.ok
                            ? (r.reply?.replacingOccurrences(of: "\n", with: " ") ?? "")
                            : (r.error?.replacingOccurrences(of: "\n", with: " ") ?? "")
                    )
                    .font(.caption)
                    .foregroundStyle(r.ok ? Color.primary : Color.red)
                    .lineLimit(1)
                    Spacer()
                }
            }
        case .fp(let key):
            if let f = store.fingerprints.first(where: { $0.recordKey == key }) {
                let match = f.match ?? false
                HStack(spacing: 8) {
                    Text(stampText(f.time, format: "MM-dd HH:mm:ss"))
                        .font(.caption.bold())
                        .monospacedDigit()
                    Text(f.label ?? f.account)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                    if let p = f.prediction {
                        Text(p)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(match ? .teal : .orange)
                        Text(f.probability.map { String(format: "%.0f%%", $0 * 100) } ?? "—")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                        Text(match ? "一致" : "不一致")
                            .font(.caption)
                            .foregroundStyle(match ? .green : .orange)
                    } else {
                        Text(f.error ?? f.warning ?? "失败")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .lineLimit(1)
                    }
                    Spacer()
                }
            }
        }
    }

    private func handleTimelineClick(_ item: TimelineHoverItem) {
        switch item {
        case .ciallo(let key):
            statusFilter = .all
            detailTab = .history
            highlightedRecordKey = key
        case .fp(let key):
            detailTab = .fingerprint
            highlightedRecordKey = key
        }
    }

    // MARK: 下半部分联动明细

    private var filteredHistoryRecords: [HistoryRecord] {
        historyInWindow
            .reversed()
            .filter { r in
                if let focusedAccount, r.account != focusedAccount { return false }
                switch statusFilter {
                case .all: return true
                case .abnormal: return r.visualStatus == .abnormal
                case .normal: return r.visualStatus == .normal
                }
            }
    }

    private var filteredFPRecords: [FPHistoryRecord] {
        fpInWindow
            .reversed()
            .filter { r in
                if let focusedAccount, r.account != focusedAccount { return false }
                return true
            }
    }

    private var detailSection: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Picker("", selection: $detailTab) {
                    ForEach(StatsDetailTab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()

                // 当前账号筛选胶囊
                if let focused = focusedAccount,
                   let meta = store.allAccounts.first(where: { $0.name == focused }) {
                    Button {
                        focusedAccount = nil
                    } label: {
                        HStack(spacing: 5) {
                            Text(meta.label)
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                if detailTab == .history {
                    Picker("", selection: $statusFilter) {
                        ForEach(RecordStatusFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.02))

            Divider()

            switch detailTab {
            case .history:
                historyDetailList
            case .fingerprint:
                fpDetailList
            case .daily:
                dailyAggregateList
            }
        }
        .frame(maxHeight: .infinity)
    }

    @ViewBuilder private var historyDetailList: some View {
        let list = filteredHistoryRecords
        if list.isEmpty {
            Text("暂无记录")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { r in
                            let highlighted = highlightedRecordKey == r.recordKey
                            TimelineHistoryRow(
                                r: r,
                                showAccountBadge: focusedAccount == nil,
                                highlighted: highlighted
                            ) { v in
                                store.updateMark(time: r.time, account: r.account, value: v)
                            }
                            .id(r.recordKey)
                            Divider()
                        }
                    }
                }
                .onChange(of: highlightedRecordKey) { _, key in
                    guard let key else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(key, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder private var fpDetailList: some View {
        let list = filteredFPRecords
        if list.isEmpty {
            Text("暂无记录")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(list) { r in
                            let highlighted = highlightedRecordKey == r.recordKey
                            TimelineFPRow(
                                r: r,
                                showAccountBadge: focusedAccount == nil,
                                highlighted: highlighted
                            )
                            .id(r.recordKey)
                            Divider()
                        }
                    }
                }
                .onChange(of: highlightedRecordKey) { _, key in
                    guard let key else { return }
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(key, anchor: .center)
                    }
                }
            }
        }
    }

    @ViewBuilder private var dailyAggregateList: some View {
        let grouped = buildDailyAggregates(records: historyInWindow.filter { focusedAccount == nil || $0.account == focusedAccount })
        if grouped.isEmpty {
            Text("暂无记录")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Text("日期").frame(width: 105, alignment: .leading)
                    Text("正常").frame(width: 60, alignment: .trailing)
                    Text("异常").frame(width: 60, alignment: .trailing)
                    Text("异常率").frame(width: 72, alignment: .trailing)
                    Text("记录").padding(.leading, 20)
                    Spacer()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(grouped, id: \.date) { day in
                            HStack(alignment: .center, spacing: 0) {
                                Text(day.date).monospacedDigit().frame(width: 105, alignment: .leading)
                                Text("\(day.normal)")
                                    .foregroundStyle(day.normal > 0 ? .green : .secondary)
                                    .frame(width: 60, alignment: .trailing)
                                Text("\(day.abnormal)")
                                    .foregroundStyle(day.abnormal > 0 ? .red : .secondary)
                                    .frame(width: 60, alignment: .trailing)
                                Text(rateText(day.abnormal, day.normal + day.abnormal))
                                    .frame(width: 72, alignment: .trailing)
                                HStack(spacing: 4) {
                                    ForEach(day.items.prefix(42)) { item in
                                        Circle()
                                            .fill(item.visualStatus.color)
                                            .frame(width: 8, height: 8)
                                            .help("\(stampText(item.time, format: "HH:mm:ss")) · \(item.label) · \(item.visualStatus.rawValue)")
                                    }
                                    if day.items.count > 42 {
                                        Text("+\(day.items.count - 42)").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                                .padding(.leading, 20)
                                Spacer()
                            }
                            .font(.callout)
                            .monospacedDigit()
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private struct DailyBucketRow {
        let date: String
        var normal = 0
        var abnormal = 0
        var items: [HistoryRecord] = []
    }

    private func buildDailyAggregates(records: [HistoryRecord]) -> [DailyBucketRow] {
        var map: [String: DailyBucketRow] = [:]
        for r in records {
            guard r.visualStatus == .normal || r.visualStatus == .abnormal else { continue }
            let day = r.date.map { formatDate($0, "yyyy-MM-dd") } ?? String(r.time.prefix(10))
            var row = map[day] ?? DailyBucketRow(date: day)
            if r.visualStatus == .normal { row.normal += 1 }
            if r.visualStatus == .abnormal { row.abnormal += 1 }
            row.items.append(r)
            map[day] = row
        }
        return map.values.sorted { $0.date > $1.date }
    }
}

// MARK: - 多账号对齐状态时间轴（区间泳道）

func timelineXPosition(date: Date, start: Date, end: Date, width: CGFloat, inset: CGFloat = 8) -> CGFloat {
    let total = max(1, end.timeIntervalSince(start))
    let ratio = date.timeIntervalSince(start) / total
    return inset + CGFloat(ratio) * max(1, width - inset * 2)
}

struct MultiAccountSwimlaneView: View {
    let accounts: [AccountMeta]
    let allHistory: [HistoryRecord]
    let fpRecords: [FPHistoryRecord]
    let bounds: (start: Date, end: Date)
    @Binding var focusedAccount: String?
    @Binding var hoveredItem: TimelineHoverItem?
    let onSelectItem: (TimelineHoverItem) -> Void

    private let leftHeaderWidth: CGFloat = 220
    private let axisHeaderHeight: CGFloat = 28
    private let laneHeight: CGFloat = 48

    var body: some View {
        let ticks = computeAxisTicks(start: bounds.start, end: bounds.end)
        let bodyHeight = min(CGFloat(accounts.count) * laneHeight + CGFloat(max(0, accounts.count - 1)), 250)

        VStack(spacing: 0) {
            // 顶部时间刻度尺
            HStack(spacing: 0) {
                HStack {
                    Text("账号")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if focusedAccount != nil {
                        Button("全显") { focusedAccount = nil }
                            .font(.caption2)
                            .buttonStyle(.borderless)
                    }
                }
                .padding(.horizontal, 12)
                .frame(width: leftHeaderWidth, height: axisHeaderHeight)

                Rectangle()
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 1, height: axisHeaderHeight)

                GeometryReader { geo in
                    let w = max(1, geo.size.width)
                    ZStack(alignment: .leading) {
                        ForEach(Array(ticks.enumerated()), id: \.offset) { _, tick in
                            let x = timelineXPosition(date: tick.date, start: bounds.start, end: bounds.end, width: w)
                            if x >= 16 && x <= w - 16 {
                                Text(tick.label)
                                    .font(.system(size: 10, weight: tick.isMajor ? .semibold : .regular))
                                    .foregroundStyle(tick.isMajor ? Color.primary.opacity(0.75) : Color.secondary)
                                    .monospacedDigit()
                                    .position(x: x, y: axisHeaderHeight / 2)
                            }
                        }
                    }
                }
                .frame(height: axisHeaderHeight)
            }
            .frame(height: axisHeaderHeight)
            .background(Color.primary.opacity(0.03))

            Divider()

            // 各账号泳道
            ScrollView(.vertical) {
                VStack(spacing: 0) {
                    ForEach(accounts) { acc in
                        let accAllHistory = allHistory.filter { $0.account == acc.name }
                        let accWindowHistory = accAllHistory.filter {
                            guard let d = $0.date else { return false }
                            return d >= bounds.start && d <= bounds.end
                        }
                        let accFP = fpRecords.filter { $0.account == acc.name }
                        let isFocused = focusedAccount == acc.name
                        let dimmed = focusedAccount != nil && !isFocused

                        HStack(spacing: 0) {
                            swimlaneAccountHeader(acc: acc, windowRecords: accWindowHistory)
                                .frame(width: leftHeaderWidth, height: laneHeight)
                                .background(isFocused ? Color.accentColor.opacity(0.09) : Color.clear)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    focusedAccount = (focusedAccount == acc.name) ? nil : acc.name
                                }

                            Rectangle()
                                .fill(Color.primary.opacity(0.08))
                                .frame(width: 1, height: laneHeight)

                            SwimlaneTrackCanvas(
                                accountHistory: accAllHistory,
                                fpRecords: accFP,
                                bounds: bounds,
                                ticks: ticks,
                                hoveredItem: $hoveredItem,
                                onSelectItem: onSelectItem
                            )
                            .frame(height: laneHeight)
                            .opacity(dimmed ? 0.42 : 1.0)
                        }
                        .frame(height: laneHeight)

                        if acc.id != accounts.last?.id {
                            Divider()
                        }
                    }
                }
            }
            .frame(height: bodyHeight)
        }
        .background(RoundedRectangle(cornerRadius: 11).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.primary.opacity(0.09), lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 11))
    }

    private func swimlaneAccountHeader(acc: AccountMeta, windowRecords: [HistoryRecord]) -> some View {
        let normal = windowRecords.filter { $0.visualStatus == .normal }.count
        let abnormal = windowRecords.filter { $0.visualStatus == .abnormal }.count
        let marked = normal + abnormal
        let sub = shortAccountSubtitle(label: acc.label, name: acc.name)

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(acc.label)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                    if !acc.configured {
                        Text("历史")
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .foregroundStyle(.secondary)
                            .background(Capsule().fill(Color.primary.opacity(0.09)))
                    }
                }
                if !sub.isEmpty {
                    Text(sub)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 2) {
                let rate = marked > 0 ? Double(abnormal) / Double(marked) : 0
                Text(marked > 0 ? "异常 \(Int(round(rate * 100)))%" : "—")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(abnormal > 0 ? .red : (marked > 0 ? .green : .secondary))
                    .monospacedDigit()
                Text("✓\(normal) ✕\(abnormal)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 12)
        .help(acc.name)
    }
}

struct AxisTick {
    let date: Date
    let label: String
    let isMajor: Bool
}

func computeAxisTicks(start: Date, end: Date) -> [AxisTick] {
    let span = max(60, end.timeIntervalSince(start))
    let cal = Calendar.current
    var out: [AxisTick] = []

    if span <= 30 * 3600 {
        let step: TimeInterval = 3 * 3600
        let firstHour = cal.date(bySetting: .minute, value: 0, of: start) ?? start
        var cur = Date(timeIntervalSince1970: floor(firstHour.timeIntervalSince1970 / step) * step)
        while cur <= end {
            if cur >= start {
                let hour = cal.component(.hour, from: cur)
                let major = hour == 0
                out.append(AxisTick(date: cur, label: formatDate(cur, major ? "MM/dd" : "HH:mm"), isMajor: major))
            }
            cur = cur.addingTimeInterval(step)
        }
    } else {
        let totalDays = max(1, Int(ceil(span / 86400.0)))
        let dayStride = max(1, Int(ceil(Double(totalDays) / 10.0)))
        var day = cal.startOfDay(for: start)
        var idx = 0
        while day <= end {
            if day >= start && idx % dayStride == 0 {
                out.append(AxisTick(date: day, label: formatDate(day, "MM/dd"), isMajor: true))
            }
            day = cal.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
            idx += 1
        }
    }
    return out
}

struct SwimlaneTrackCanvas: View {
    let accountHistory: [HistoryRecord]
    let fpRecords: [FPHistoryRecord]
    let bounds: (start: Date, end: Date)
    let ticks: [AxisTick]
    @Binding var hoveredItem: TimelineHoverItem?
    let onSelectItem: (TimelineHoverItem) -> Void

    private let maxGap: TimeInterval = 12 * 3600
    @State private var hoverX: CGFloat?

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = geo.size.height
            let hasFP = !fpRecords.isEmpty
            let mainCenterY: CGFloat = hasFP ? h * 0.40 : h * 0.50
            let fpCenterY: CGFloat = h * 0.80

            Canvas { ctx, size in
                // 1. 垂直时间网格线
                for tick in ticks {
                    let x = xPos(tick.date, width: size.width)
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    ctx.stroke(
                        path,
                        with: .color(Color.primary.opacity(tick.isMajor ? 0.08 : 0.035)),
                        lineWidth: tick.isMajor ? 1 : 0.5
                    )
                }

                // 基线导轨
                var rail = Path()
                rail.move(to: CGPoint(x: 0, y: mainCenterY))
                rail.addLine(to: CGPoint(x: size.width, y: mainCenterY))
                ctx.stroke(rail, with: .color(Color.primary.opacity(0.05)), lineWidth: 1)

                let datedHistory: [(HistoryRecord, Date)] = accountHistory.compactMap { r in
                    guard let d = r.date else { return nil }
                    return (r, d)
                }

                // 2. 相邻检测之间的浅色连续状态色带（间隔 <= 12h；遇额度不足/错误则中断留白）
                if !datedHistory.isEmpty {
                    let bandH: CGFloat = 17
                    for idx in datedHistory.indices {
                        let (rec, d0) = datedHistory[idx]
                        guard rec.ok, rec.visualStatus == .normal || rec.visualStatus == .abnormal else { continue }
                        let nextDate: Date? = (idx + 1 < datedHistory.count) ? datedHistory[idx + 1].1 : nil
                        let rawEnd: Date
                        if let nd = nextDate {
                            rawEnd = min(nd, d0.addingTimeInterval(maxGap))
                        } else {
                            rawEnd = min(Date(), d0.addingTimeInterval(min(maxGap, 45 * 60)))
                        }
                        if rawEnd <= bounds.start || d0 >= bounds.end || rawEnd <= d0 { continue }
                        let x0 = max(6, xPos(d0, width: size.width))
                        let x1 = min(size.width - 6, xPos(rawEnd, width: size.width))
                        if x1 - x0 >= 1 {
                            let rect = CGRect(x: x0, y: mainCenterY - bandH / 2, width: x1 - x0, height: bandH)
                            let rrect = Path(roundedRect: rect, cornerRadius: 4)
                            ctx.fill(rrect, with: .color(rec.visualStatus.color.opacity(0.22)))
                        }
                    }
                }

                // 3. 每次真实采样节点（仅正常/异常）
                for (rec, d) in datedHistory where d >= bounds.start && d <= bounds.end {
                    guard rec.ok, rec.visualStatus == .normal || rec.visualStatus == .abnormal else { continue }
                    let x = xPos(d, width: size.width)
                    let isHovered = hoveredItem == .ciallo(rec.recordKey)
                    let color = rec.visualStatus.color
                    let dotW: CGFloat = isHovered ? 6.5 : 4.0
                    let dotH: CGFloat = isHovered ? 21.0 : 15.0
                    let rect = CGRect(x: x - dotW / 2, y: mainCenterY - dotH / 2, width: dotW, height: dotH)
                    let capsule = Path(roundedRect: rect, cornerRadius: dotW / 2)
                    ctx.fill(capsule, with: .color(color))
                    if isHovered {
                        ctx.stroke(capsule, with: .color(.white), lineWidth: 1.2)
                    }
                }

                // 4. 底部指纹子轨叠加
                for fp in fpRecords {
                    guard let d = fp.date, d >= bounds.start, d <= bounds.end else { continue }
                    let x = xPos(d, width: size.width)
                    let isHovered = hoveredItem == .fp(fp.recordKey)
                    let r: CGFloat = isHovered ? 5.8 : 4.2
                    var shape = Path()
                    if fp.prediction != nil && fp.match == false {
                        shape.move(to: CGPoint(x: x, y: fpCenterY - r))
                        shape.addLine(to: CGPoint(x: x + r, y: fpCenterY + r))
                        shape.addLine(to: CGPoint(x: x - r, y: fpCenterY + r))
                        shape.closeSubpath()
                        ctx.fill(shape, with: .color(.orange))
                    } else if fp.prediction != nil {
                        shape.move(to: CGPoint(x: x, y: fpCenterY - r))
                        shape.addLine(to: CGPoint(x: x + r, y: fpCenterY))
                        shape.addLine(to: CGPoint(x: x, y: fpCenterY + r))
                        shape.addLine(to: CGPoint(x: x - r, y: fpCenterY))
                        shape.closeSubpath()
                        ctx.fill(shape, with: .color(.teal))
                    } else {
                        let circle = CGRect(x: x - r * 0.7, y: fpCenterY - r * 0.7, width: r * 1.4, height: r * 1.4)
                        ctx.fill(Path(ellipseIn: circle), with: .color(.red))
                    }
                }

                // 5. 鼠标游标参考竖线
                if let hx = hoverX {
                    var guide = Path()
                    guide.move(to: CGPoint(x: hx, y: 0))
                    guide.addLine(to: CGPoint(x: hx, y: size.height))
                    ctx.stroke(guide, with: .color(Color.primary.opacity(0.16)), lineWidth: 0.8)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let pt):
                    hoverX = pt.x
                    hoveredItem = nearestItem(at: pt, width: w, height: h, hasFP: hasFP)
                case .ended:
                    hoverX = nil
                    hoveredItem = nil
                }
            }
            .simultaneousGesture(
                SpatialTapGesture().onEnded { event in
                    if let hit = nearestItem(at: event.location, width: w, height: h, hasFP: hasFP) {
                        onSelectItem(hit)
                    }
                }
            )
        }
    }

    private func xPos(_ date: Date, width: CGFloat) -> CGFloat {
        timelineXPosition(date: date, start: bounds.start, end: bounds.end, width: width)
    }

    private func nearestItem(at pt: CGPoint, width: CGFloat, height: CGFloat, hasFP: Bool) -> TimelineHoverItem? {
        let maxSnapPx: CGFloat = 14
        var bestDist = maxSnapPx
        var best: TimelineHoverItem?

        if hasFP && pt.y > height * 0.62 {
            for fp in fpRecords {
                guard let d = fp.date, d >= bounds.start, d <= bounds.end else { continue }
                let dist = abs(xPos(d, width: width) - pt.x)
                if dist <= bestDist {
                    bestDist = dist
                    best = .fp(fp.recordKey)
                }
            }
            if best != nil { return best }
        }

        for rec in accountHistory {
            guard rec.ok, rec.visualStatus == .normal || rec.visualStatus == .abnormal else { continue }
            guard let d = rec.date, d >= bounds.start && d <= bounds.end else { continue }
            let dist = abs(xPos(d, width: width) - pt.x)
            if dist <= bestDist {
                bestDist = dist
                best = .ciallo(rec.recordKey)
            }
        }

        if best == nil && hasFP {
            for fp in fpRecords {
                guard let d = fp.date, d >= bounds.start && d <= bounds.end else { continue }
                let dist = abs(xPos(d, width: width) - pt.x)
                if dist <= bestDist {
                    bestDist = dist
                    best = .fp(fp.recordKey)
                }
            }
        }
        return best
    }
}

// MARK: - 明细行视图

struct TimelineHistoryRow: View {
    let r: HistoryRecord
    let showAccountBadge: Bool
    let highlighted: Bool
    let onMark: (String?) -> Void

    var body: some View {
        let st = r.visualStatus
        let sub = shortAccountSubtitle(label: r.label, name: r.account)
        HStack(alignment: .top, spacing: 12) {
            Text(stampText(r.time, format: "MM-dd HH:mm:ss"))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 118, alignment: .leading)

            if showAccountBadge {
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.label).font(.caption.weight(.semibold))
                    if !sub.isEmpty {
                        Text(sub).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(width: 135, alignment: .leading)
                .help(r.account)
            }

            Image(systemName: r.ok ? (st == .abnormal ? "exclamationmark.circle.fill" : "checkmark.circle.fill") : "minus.circle")
                .foregroundStyle(r.ok ? st.color : .secondary)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 3) {
                Text(metaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(r.ok ? ((r.reply?.isEmpty == false) ? r.reply! : "（无文字输出）") : (r.error ?? "未知错误"))
                    .font(.callout)
                    .foregroundStyle(r.ok ? Color.primary : Color.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            if r.ok {
                MarkButtons(mark: r.mark, compact: true, onMark: onMark)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(highlighted ? Color.accentColor.opacity(0.12) : Color.clear)
    }

    private var metaLine: String {
        if r.ok {
            return "首字 \(secText(r.first_token)) · 总计 \(secText(r.total)) · 输入 \(numText(r.input))（缓存 \(numText(r.cached))）· 输出 \(numText(r.output))（思考 \(numText(r.reasoning))）"
        }
        let status = (r.status ?? 200) != 200 ? "HTTP \(r.status!) · " : ""
        return "\(status)耗时 \(secText(r.total))"
    }
}

struct TimelineFPRow: View {
    let r: FPHistoryRecord
    let showAccountBadge: Bool
    let highlighted: Bool

    var body: some View {
        let label = r.label ?? r.account
        let sub = shortAccountSubtitle(label: label, name: r.account)
        HStack(spacing: 12) {
            Text(stampText(r.time, format: "MM-dd HH:mm:ss"))
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(width: 118, alignment: .leading)

            if showAccountBadge {
                VStack(alignment: .leading, spacing: 1) {
                    Text(label).font(.caption.weight(.semibold))
                    if !sub.isEmpty {
                        Text(sub).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .frame(width: 135, alignment: .leading)
                .help(r.account)
            }

            if let p = r.prediction {
                let match = r.match == true
                Image(systemName: match ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(match ? .green : .orange)
                Text(p).font(.callout.weight(.semibold)).textSelection(.enabled)
                Text("置信度 " + (r.probability.map { String(format: "%.0f%%", $0 * 100) } ?? "—"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Text(match ? "一致" : "不一致")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .foregroundStyle(match ? .green : .orange)
                    .background(Capsule().fill((match ? Color.green : Color.orange).opacity(0.13)))
            } else if r.warning != nil && r.error == nil {
                Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                Text("未得出结果（\(r.warning!)）").font(.callout).foregroundStyle(.secondary)
            } else {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                Text(r.error ?? "失败").font(.callout).foregroundStyle(.red).lineLimit(2)
            }

            Spacer(minLength: 8)

            Text("配置 \(r.model ?? "—") · 耗时 \(secText(r.total))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()

            Circle()
                .fill(r.warning == nil ? Color.clear : Color.yellow)
                .frame(width: 8, height: 8)
                .help(r.warning ?? "")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(highlighted ? Color.accentColor.opacity(0.12) : Color.clear)
    }
}

// MARK: - 视图 3：账号管理（内嵌页，支持排序与安全校验）

struct KeysManageView: View {
    @EnvironmentObject var store: AppStore
    @State private var entries: [KeyEntry] = []
    @State private var loading = true
    @State private var saving = false
    @State private var errorMessage: String?
    @State private var revealed: Set<UUID> = []

    var body: some View {
        let host = URL(string: store.baseURL)?.host ?? store.baseURL
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text("账号管理").font(.headline)
                Text(host).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Spacer()
                Button {
                    entries.append(KeyEntry(label: "", name: "", api_key: ""))
                } label: {
                    Label("添加", systemImage: "plus")
                }
                .disabled(store.anyRunning)

                Button("刷新") { loadEntries() }
                    .disabled(loading || store.anyRunning)

                Button("保存") { saveEntries() }
                    .buttonStyle(.borderedProminent)
                    .disabled(loading || saving || store.anyRunning)
            }
            .padding(18)

            if let errorMessage {
                HStack {
                    Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red)
                    Text(errorMessage).font(.callout).foregroundStyle(.red)
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 10)
            }

            Divider()

            if loading {
                ProgressView("读取中…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if entries.isEmpty {
                VStack(spacing: 12) {
                    Text("暂无账号").foregroundStyle(.secondary)
                    Button("添加账号") {
                        entries.append(KeyEntry(label: "", name: "", api_key: ""))
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            Text("").frame(width: 52, alignment: .leading)
                            Text("标签").frame(width: 140, alignment: .leading)
                            Text("账号标识").frame(width: 260, alignment: .leading)
                            Text("API Key")
                            Spacer()
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.bottom, 2)

                        ForEach(Array(entries.enumerated()), id: \.element.id) { idx, entry in
                            HStack(spacing: 10) {
                                HStack(spacing: 2) {
                                    Button {
                                        guard idx > 0 else { return }
                                        entries.swapAt(idx, idx - 1)
                                    } label: {
                                        Image(systemName: "chevron.up")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(idx == 0 || store.anyRunning)

                                    Button {
                                        guard idx + 1 < entries.count else { return }
                                        entries.swapAt(idx, idx + 1)
                                    } label: {
                                        Image(systemName: "chevron.down")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(idx + 1 >= entries.count || store.anyRunning)
                                }
                                .frame(width: 52, alignment: .leading)

                                TextField("日区", text: binding(for: entry.id, keyPath: \.label))
                                    .frame(width: 140)

                                TextField("GPT(日区)-xxx@gmail.com", text: binding(for: entry.id, keyPath: \.name))
                                    .frame(width: 260)

                                if revealed.contains(entry.id) {
                                    TextField("sk-…", text: binding(for: entry.id, keyPath: \.api_key))
                                } else {
                                    SecureField("sk-…", text: binding(for: entry.id, keyPath: \.api_key))
                                }

                                Button {
                                    if revealed.contains(entry.id) {
                                        revealed.remove(entry.id)
                                    } else {
                                        revealed.insert(entry.id)
                                    }
                                } label: {
                                    Image(systemName: revealed.contains(entry.id) ? "eye.slash" : "eye")
                                }
                                .buttonStyle(.borderless)
                                .help("显示/隐藏 Key")

                                Button {
                                    entries.removeAll { $0.id == entry.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.red)
                                .disabled(store.anyRunning)
                                .help("移除此账号")
                            }
                            .textFieldStyle(.roundedBorder)
                            .padding(.vertical, 3)
                        }
                    }
                    .padding(18)
                }
            }
        }
        .task { loadEntries() }
    }

    private func binding(for id: UUID, keyPath: WritableKeyPath<KeyEntry, String>) -> Binding<String> {
        Binding(
            get: { entries.first(where: { $0.id == id })?[keyPath: keyPath] ?? "" },
            set: { newVal in
                if let i = entries.firstIndex(where: { $0.id == id }) {
                    entries[i][keyPath: keyPath] = newVal
                }
            }
        )
    }

    private func loadEntries() {
        loading = true
        errorMessage = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let (data, err, _) = runPython(["--accounts-json"])
            let info = try? JSONDecoder().decode(AccountsInfo.self, from: data)
            DispatchQueue.main.async {
                loading = false
                if let info {
                    entries = info.accounts
                } else {
                    errorMessage = "读取配置失败：\(err)"
                }
            }
        }
    }

    private func saveEntries() {
        var cleaned: [KeyEntry] = []
        for (i, e) in entries.enumerated() {
            let key = e.api_key.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = e.label.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = e.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if key.isEmpty {
                if label.isEmpty && name.isEmpty { continue }
                errorMessage = "第 \(i + 1) 行没有填写 API Key。"
                return
            }
            cleaned.append(KeyEntry(label: label, name: name, api_key: key))
        }
        guard let body = try? JSONEncoder().encode(cleaned) else { return }
        errorMessage = nil
        saving = true
        DispatchQueue.global(qos: .userInitiated).async {
            let (_, err, status) = runPython(["--save-accounts"], input: body)
            DispatchQueue.main.async {
                saving = false
                if status != 0 {
                    errorMessage = "保存失败：\(err.trimmingCharacters(in: .whitespacesAndNewlines))"
                    return
                }
                store.loadLocalBundle(preserveSelection: true)
                loadEntries()
                store.showToast("已保存 \(cleaned.count) 个账号配置")
            }
        }
    }
}

// MARK: - 服务器直连：开通检测 Key 后直接检测某个账号

enum CheckKind { case ciallo, fingerprint }

extension AppStore {
    /// 用 setup_fingerprint.sh 建指纹检测环境（数据目录里的 .venv）。
    func installFingerprintEnv() {
        guard !installingFP else { return }
        installingFP = true
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = [CialloFiles.dir.appendingPathComponent("setup_fingerprint.sh").path]
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            var text = ""
            do {
                try p.run()
                text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                p.waitUntilExit()
            } catch { text = error.localizedDescription }
            let ok = p.terminationReason == .exit && p.terminationStatus == 0 && FileManager.default.fileExists(atPath: venvPython())
            DispatchQueue.main.async {
                self.installingFP = false
                if ok {
                    self.fatalMessage = nil
                    self.showToast("指纹检测环境已就绪")
                } else {
                    let last = text.split(separator: "\n").last.map(String.init) ?? "未知错误"
                    self.fatalMessage = "安装指纹检测环境失败：\(last)"
                }
            }
        }
    }

    /// 服务器页上点某个账号的检测：本地还没有它的 Key 就先在服务器上开通并写进配置，然后切到检测台开跑。
    /// 账号标识用 sub2api 里的账号名，和以前手工配置的一致时历史与标记自然接上。
    @MainActor
    func check(_ account: ServerAccount, kind: CheckKind) async {
        guard !preparing.contains(account.id) else { return }
        preparing.insert(account.id)
        defer { preparing.remove(account.id) }
        if !cards.contains(where: { $0.name == account.name }) {
            let key: String
            switch await AdminStore.shared.checkKey(for: account) {
            case .success(let k): key = k
            case .failure(let failure):
                showToast(failure.message)
                AdminStore.shared.message = failure.message
                return
            }
            let entry = KeyEntry(label: account.label, name: account.name, api_key: key)
            let error: String? = await Task.detached {
                let (data, err, _) = runPython(["--accounts-json"])
                var entries = (try? JSONDecoder().decode(AccountsInfo.self, from: data))?.accounts ?? []
                if FileManager.default.fileExists(atPath: CialloFiles.dir.appendingPathComponent("ciallo.config.json").path), data.isEmpty {
                    return "读取配置失败：\(err)"
                }
                entries.append(entry)
                guard let body = try? JSONEncoder().encode(entries) else { return "配置无法编码" }
                let (_, saveErr, status) = runPython(["--save-accounts"], input: body)
                return status == 0 ? nil : "保存失败：\(saveErr.trimmingCharacters(in: .whitespacesAndNewlines))"
            }.value
            if let error { showToast(error); AdminStore.shared.message = error; return }
            await reloadBundle()
        }
        guard let card = cards.first(where: { $0.name == account.name }) else {
            showToast("配置里没有找到账号 \(account.name)")
            return
        }
        activeTab = .bench
        switch kind {
        case .ciallo: runCiallo(indexes: [card.id])
        case .fingerprint: runFingerprint(indexes: [card.id])
        }
    }

    /// 重新读本地数据并等它生效。
    @MainActor
    func reloadBundle() async {
        let bundle: AppDataBundle? = await Task.detached {
            let (data, _, _) = runPython(["--app-data-json"])
            return try? JSONDecoder().decode(AppDataBundle.self, from: data)
        }.value
        initialLoading = false
        if let bundle { applyBundle(bundle, preserveSelection: true) }
    }

    /// 清掉服务器上为检测开通的分组和 Key，并把对应的 Key 从本地配置里去掉（历史和标记保留）。
    @MainActor
    func removeCheckKeys() async {
        let result = await AdminStore.shared.removeCheckKeys()
        if !result.keys.isEmpty {
            let removed = result.keys
            _ = await Task.detached {
                let (data, _, _) = runPython(["--accounts-json"])
                guard let info = try? JSONDecoder().decode(AccountsInfo.self, from: data) else { return }
                let kept = info.accounts.filter { !removed.contains($0.api_key) }
                guard kept.count != info.accounts.count, let body = try? JSONEncoder().encode(kept) else { return }
                runPython(["--save-accounts"], input: body)
            }.value
            await reloadBundle()
        }
        let text = result.failures.isEmpty ? "已清理 \(result.keys.count) 个检测 Key 及其分组" : "部分未清理：" + result.failures.joined(separator: "；")
        showToast(text)
        AdminStore.shared.message = result.failures.isEmpty ? nil : text
        await AdminStore.shared.refresh()
    }
}

// MARK: - 窗口

/// Ciallo 检测与服务器概览的独立大窗口（主窗口只有 385 宽，放不下）。
@MainActor
final class CialloWindow {
    static let shared = CialloWindow()
    private var window: NSWindow?
    let store = AppStore()
    var isVisible: Bool { window?.isVisible == true }

    func show(tab: AppTab? = nil) {
        CialloFiles.prepare()
        if let tab { store.activeTab = tab }
        if let note = CialloFiles.importNote { store.showToast(note, seconds: 12) }
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: appWindowWidth, height: appWindowHeight),
                                  styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
            window.contentView = NSHostingView(rootView: MainWindowView().environmentObject(store))
            window.title = "Ciallo 检测"
            window.isReleasedWhenClosed = false
            window.setFrameAutosaveName("QieHaoCiallo")
            if window.frame.origin == .zero { window.center() }
            self.window = window
        } else if !store.anyRunning {
            store.loadLocalBundle(preserveSelection: true)
        }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }
}
