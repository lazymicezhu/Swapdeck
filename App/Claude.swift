import Foundation
import Observation
import Darwin

/// An Anthropic-compatible relay for the Claude desktop app (third-party mode).
struct ClaudeProvider: Codable, Hashable, Identifiable {
    var id = UUID()
    var name = ""
    var baseURL = ""
    /// What one unit of the relay's credit costs, in `money` (zzq.si ¥7, Lazymice $1). The name is from when it was always yuan.
    var cnyPerUnit = 1.0
    /// A subscription kept only for its spend record (no relay to ask for quota windows): 用量 labels it 订阅.
    var subscription: Bool?
    /// nil when saved before relays had a currency; see `Money.legacy`.
    var currency: Money?

    var money: Money { currency ?? Money.legacy(ratio: cnyPerUnit, lazymice: root?.host?.lowercased() == Sub2API.site.host?.lowercased()) }
    /// Credit in US dollars; a yuan-billed relay is converted at `cnyPerUSD`.
    func usd(_ credit: Double, cnyPerUSD: Double) -> Double { credit * cnyPerUnit / (money == .cny ? cnyPerUSD : 1) }

    var keyAccount: String { "claude.key.\(id.uuidString)" }
    /// Optional new-api system access token, for spend per day.
    var accessAccount: String { "claude.access.\(id.uuidString)" }
    var root: URL? { Endpoint.root(from: baseURL) }
    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? (root?.host ?? "未命名") : trimmed
    }
}

/// The Claude desktop app's third-party gateway config, plus ~/.claude/settings.json for the command line.
enum ClaudeConfig {
    enum Failure: Error { case unreadable, writeFailed }

    static let defaultContextTokens = 200_000
    static var settings: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude/settings.json") }
    static var desktopLibrary: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Claude-3p/configLibrary", isDirectory: true)
    }
    static var hasDesktopLibrary: Bool { FileManager.default.fileExists(atPath: desktopLibrary.appendingPathComponent("_meta.json").path) }

    /// When the files `currentBaseURL` reads were last changed (the library folder changes on every atomic save).
    static func modificationDates() -> [Date?] {
        [desktopLibrary, desktopLibrary.appendingPathComponent("_meta.json"), settings].map {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
    }

    /// The gateway the desktop app's applied entry points at, else the command line's base URL.
    static func currentBaseURL() -> String? {
        let lib = desktopLibrary
        if let meta = JSON.object(at: lib.appendingPathComponent("_meta.json")), let applied = meta["appliedId"] as? String,
           let entry = JSON.object(at: lib.appendingPathComponent("\(applied).json")),
           let url = entry["inferenceGatewayBaseUrl"] as? String {
            return url
        }
        return (JSON.object(at: settings)?["env"] as? [String: Any])?["ANTHROPIC_BASE_URL"] as? String
    }

    /// Points the command line at the relay and fills in a 200K context cap if unset (the first original is backed up).
    static func applyCLI(baseURL: String, token: String) throws {
        let fm = FileManager.default
        var object: [String: Any] = [:]
        var mode = 0o600
        if fm.fileExists(atPath: settings.path) {
            guard let data = try? Data(contentsOf: settings),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw Failure.unreadable }
            object = parsed
            mode = ((try? fm.attributesOfItem(atPath: settings.path))?[.posixPermissions] as? Int) ?? 0o600
            let backup = Disk.url("claude-settings.backup.json")
            if !fm.fileExists(atPath: backup.path) { try? data.write(to: backup, options: .atomic); chmod(backup.path, 0o600) }
        } else {
            try? fm.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        var env = object["env"] as? [String: Any] ?? [:]
        env["ANTHROPIC_BASE_URL"] = baseURL
        env["ANTHROPIC_AUTH_TOKEN"] = token
        // Cap the context at 200K (relays bill per token, and many don't serve 1M); keep a value the user set.
        for key in ["CLAUDE_CODE_MAX_CONTEXT_TOKENS", "CLAUDE_CODE_AUTO_COMPACT_WINDOW"] where env[key] == nil {
            env[key] = String(defaultContextTokens)
        }
        object["env"] = env
        try writeJSON(object, to: settings, mode: mode & 0o777)
    }

    /// Writes (or updates) the relay's entry in Claude-3p/configLibrary and makes it the applied one.
    /// Returns false when the desktop app has never been set up for third-party mode.
    @discardableResult
    static func applyDesktop(id: UUID, name: String, baseURL: String, token: String) throws -> Bool {
        let lib = desktopLibrary
        let metaURL = lib.appendingPathComponent("_meta.json")
        guard var meta = JSON.object(at: metaURL) else { return false }
        let entryID = id.uuidString.lowercased()
        let entryURL = lib.appendingPathComponent("\(entryID).json")
        // Start from this relay's entry, else the applied one, so settings like egress hosts carry over.
        var entry = JSON.object(at: entryURL)
            ?? (meta["appliedId"] as? String).flatMap { JSON.object(at: lib.appendingPathComponent("\($0).json")) } ?? [:]
        entry["inferenceProvider"] = "gateway"
        entry["inferenceGatewayBaseUrl"] = baseURL
        entry["inferenceGatewayApiKey"] = token
        entry["inferenceGatewayAuthScheme"] = "bearer"
        entry.removeValue(forKey: "inferenceCredentialKind")
        try writeJSON(entry, to: entryURL, mode: 0o600)
        var entries = meta["entries"] as? [[String: Any]] ?? []
        let label = "切号 · \(name)"
        if let index = entries.firstIndex(where: { ($0["id"] as? String) == entryID }) {
            entries[index]["name"] = label
        } else {
            entries.append(["id": entryID, "name": label])
        }
        meta["entries"] = entries
        meta["appliedId"] = entryID
        try writeJSON(meta, to: metaURL, mode: 0o600)
        return true
    }

    private static func writeJSON(_ object: [String: Any], to url: URL, mode: Int) throws {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .withoutEscapingSlashes]),
              Disk.replace(url, with: data, mode: mode) else { throw Failure.writeFailed }
    }
}

/// Claude relays, which one the desktop app uses, and each one's balance.
@Observable @MainActor
final class ClaudeStore {
    static let shared = ClaudeStore()

    private(set) var providers: [ClaudeProvider] = []
    /// Deleted relays, kept only so 用量 still shows their spend under their name and rate.
    private(set) var retired: [ClaudeProvider] = []
    private(set) var balances: [UUID: (credit: Double, at: Date)] = [:]
    /// 5-hour and weekly windows, for relays that sell seats (sub2api `subscription`).
    private(set) var quotas: [UUID: RelayQuota] = [:]
    private(set) var errors: [UUID: String] = [:]
    private(set) var refreshing = false
    private(set) var refreshedAt: Date?
    /// The last action's result for the toast; clears itself after a few seconds so switching tabs doesn't show it again.
    private(set) var message: String? { didSet { messageExpiry?.cancel(); messageExpiry = MessageExpiry.schedule(message) { [weak self] in self?.message = nil } } }
    @ObservationIgnored private var messageExpiry: Task<Void, Never>?
    /// Bumped when the config files may have changed, so `activeID` is read again.
    private var configVersion = 0
    /// The configured base URL as of `configVersion` and the config files' modification dates; `activeID` is read
    /// on every redraw, and parsing the files each time is wasted work.
    @ObservationIgnored private var configCache: (version: Int, stamps: [Date?], url: String?)?
    /// A switch is under way (checking whether Claude is busy), so a second click doesn't start another.
    @ObservationIgnored private var switching = false

    private let defaults = UserDefaults.standard
    private static let file = "claude-providers.json"
    private struct Saved: Codable { var providers: [ClaudeProvider]; var retired: [ClaudeProvider]? }

    private init() {
        let saved = Disk.read(Saved.self, Self.file)
        providers = saved?.providers ?? []
        retired = saved?.retired ?? []
    }

    /// The relay the desktop app is configured for now, matched by base URL.
    var activeID: UUID? {
        let stamps = ClaudeConfig.modificationDates()
        let url: String?
        if let configCache, configCache.version == configVersion, configCache.stamps == stamps {
            url = configCache.url
        } else {
            url = ClaudeConfig.currentBaseURL()
            configCache = (configVersion, stamps, url)
        }
        return providers.first { Endpoint.sameRoot($0.baseURL, url) }?.id
    }

    private func save() { Disk.write(Saved(providers: providers, retired: retired.isEmpty ? nil : retired), Self.file) }

    // MARK: Switching

    func switchTo(_ id: UUID) {
        guard !switching, let provider = providers.first(where: { $0.id == id }) else { return }
        switching = true
        Task {
            await perform(provider)
            switching = false
        }
    }

    private func perform(_ provider: ClaudeProvider) async {
        let running = AppActivity.isRunning(AppActivity.claudeBundle)
        if running, await AppActivity.claudeBusy() { BusyAlert.show("Claude"); return }
        guard let key = Secrets.get(provider.keyAccount), let root = provider.root else {
            message = "\(provider.displayName) 还没有 API Key 或地址无效。"; return
        }
        guard ClaudeConfig.hasDesktopLibrary else {
            message = "Claude 桌面端还没开启第三方模式（没有 Claude-3p/configLibrary）。请先在 Claude 桌面端里配置一次第三方网关。"
            return
        }
        do {
            try ClaudeConfig.applyDesktop(id: provider.id, name: provider.displayName, baseURL: root.absoluteString, token: key)
        } catch {
            message = "写入 Claude 桌面端配置失败，仍走原来的线路。"; return
        }
        var note = ""
        do { try ClaudeConfig.applyCLI(baseURL: root.absoluteString, token: key) } catch { note = "（命令行配置 ~/.claude/settings.json 没能写入）" }
        configVersion += 1
        let name = provider.displayName
        if running {
            message = "已切到 \(name)\(note)，正在重启 Claude…"
            AppRestarter.restart(bundle: AppActivity.claudeBundle, appName: "Claude") { [weak self] result in
                self?.message = "已切到 \(name)\(note)。\(result)"
            }
        } else {
            message = "已切到 \(name)\(note)。下次打开 Claude 时生效。"
        }
        Task { await refresh(provider) }
    }

    // MARK: Editing

    @discardableResult
    func save(_ provider: ClaudeProvider, key: String, accessToken: String = "") -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            do { try Secrets.set(trimmed, for: provider.keyAccount) } catch { return false }
        }
        let access = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        if !access.isEmpty {
            do { try Secrets.set(access, for: provider.accessAccount) } catch { return false }
        }
        let wasActive = provider.id == activeID
        if let index = providers.firstIndex(where: { $0.id == provider.id }) { providers[index] = provider } else { providers.append(provider) }
        save()
        // Already in use: rewrite the config so a new key or URL takes effect on Claude's next start.
        if wasActive, let key = Secrets.get(provider.keyAccount), let root = provider.root {
            _ = try? ClaudeConfig.applyDesktop(id: provider.id, name: provider.displayName, baseURL: root.absoluteString, token: key)
            try? ClaudeConfig.applyCLI(baseURL: root.absoluteString, token: key)
            configVersion += 1
            message = "已更新 \(provider.displayName)，重启 Claude 后生效。"
        }
        Task { await refresh(provider) }
        return true
    }

    func delete(_ id: UUID) {
        guard let provider = providers.first(where: { $0.id == id }), id != activeID else { return }
        do { try Secrets.set([provider.keyAccount: nil, provider.accessAccount: nil]) } catch {
            message = "没能删除 \(provider.displayName) 保存的 Key，检查一下本机文件权限。"; return
        }
        providers.removeAll { $0.id == id }
        retired.removeAll { $0.id == id }
        retired.append(provider)
        balances[id] = nil; quotas[id] = nil; errors[id] = nil
        save()
    }

    func hasKey(_ provider: ClaudeProvider) -> Bool { Secrets.get(provider.keyAccount) != nil }

    // MARK: Balance

    func refreshAll() async {
        guard !refreshing else { return }
        refreshing = true
        configVersion += 1
        await withTaskGroup(of: Void.self) { group in
            for provider in providers where provider.subscription != true { group.addTask { await self.refresh(provider) } }
        }
        await UsageStore.shared.refreshClaudeCode()
        refreshing = false
        refreshedAt = Date()
    }

    func refresh(_ provider: ClaudeProvider) async {
        guard let key = Secrets.get(provider.keyAccount), let root = provider.root else { errors[provider.id] = "没有 API Key"; return }
        switch await RelayBalance.read(root: root, key: key) {
        case .success(let reading):
            balances[provider.id] = (reading.credit, Date()); quotas[provider.id] = reading.quota; errors[provider.id] = nil
            UsageStore.shared.recordBalance(provider.id, credit: reading.credit)
        case .failure(let failure): balances[provider.id] = nil; quotas[provider.id] = nil; errors[provider.id] = failure.message
        }
        await UsageStore.shared.refreshRelay(provider.id, root: root, key: key, accessToken: Secrets.get(provider.accessAccount))
    }

    // MARK: Import

    func importProviders(_ imported: [ClaudeProvider]) {
        providers = imported
        save()
    }
}
