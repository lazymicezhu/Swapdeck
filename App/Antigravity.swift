import Foundation
import Observation
import Darwin

struct AGGroup: Codable, Hashable, Identifiable {
    var id: String { name }
    var name: String
    var models: String?
    var fiveHour: CodexWindow?
    var week: CodexWindow?
}

struct AGStatus: Codable {
    var email: String?
    var plan: String?
    var groups: [AGGroup]
    var readAt: Date
    var viaOAuth = false
}

struct AGError: Error {
    let message: String
}

/// Probes the local Antigravity language_server discovered under ~/.gemini/*/daemon/*.json.
enum AGLocal {
    struct Endpoint: Sendable {
        let pid: Int32
        let httpPort: Int
        let csrfToken: String
        let modified: Date
    }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 8
        return URLSession(configuration: cfg)
    }()

    static func endpoints() -> [Endpoint] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini", isDirectory: true)
        let dirs = [
            home.appendingPathComponent("antigravity/daemon", isDirectory: true),
            home.appendingPathComponent("antigravity-cli/daemon", isDirectory: true),
        ]
        var found: [Endpoint] = []
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for url in items where url.pathExtension == "json" {
                guard let data = try? Data(contentsOf: url),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                      let pidNum = obj["pid"] as? NSNumber,
                      let portNum = obj["httpPort"] as? NSNumber,
                      let csrf = obj["csrfToken"] as? String, !csrf.isEmpty else { continue }
                let pid = pidNum.int32Value
                let port = portNum.intValue
                guard pid > 0, port > 0 else { continue }
                guard kill(pid, 0) == 0 || errno == EPERM else { continue }
                let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                found.append(Endpoint(pid: pid, httpPort: port, csrfToken: csrf, modified: mtime))
            }
        }
        return found.sorted { $0.modified > $1.modified }
    }

    static func post(path: String, endpoint: Endpoint) async throws -> [String: Any] {
        guard let url = URL(string: "http://127.0.0.1:\(endpoint.httpPort)\(path)") else {
            throw URLError(.badURL)
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data("{}".utf8)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        req.setValue(endpoint.csrfToken, forHTTPHeaderField: "X-Codeium-Csrf-Token")
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        guard let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw URLError(.cannotDecodeContentData)
        }
        return dict
    }

    static func fetch() async -> Result<AGStatus, AGError> {
        let list = endpoints()
        guard !list.isEmpty else { return .failure(AGError(message: "Antigravity 未运行")) }
        for endpoint in list {
            guard let summary = try? await post(
                path: "/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary",
                endpoint: endpoint
            ) else { continue }
            let groups = parseGroups(from: summary)
            var email: String?
            var plan: String?
            if let statusObj = try? await post(
                path: "/exa.language_server_pb.LanguageServerService/GetUserStatus",
                endpoint: endpoint
            ), let userStatus = statusObj["userStatus"] as? [String: Any] {
                if let mail = userStatus["email"] as? String, !mail.isEmpty { email = mail }
                if let tier = userStatus["userTier"] as? [String: Any],
                   let desc = tier["description"] as? String, !desc.isEmpty {
                    plan = desc
                }
            }
            return .success(AGStatus(email: email, plan: plan, groups: groups, readAt: Date(), viaOAuth: false))
        }
        return .failure(AGError(message: "读不到 Antigravity 的额度"))
    }

    static func parseGroups(from root: [String: Any]) -> [AGGroup] {
        let container = (root["response"] as? [String: Any]) ?? root
        let rawGroups = (container["groups"] as? [[String: Any]]) ?? []
        return rawGroups.compactMap { raw in
            guard let displayName = raw["displayName"] as? String, !displayName.isEmpty else { return nil }
            let name = switch displayName {
            case "Gemini Models": "Gemini"
            case "Claude and GPT models": "Claude / GPT"
            default: displayName
            }
            let rawDesc = raw["description"] as? String
            let prefix = "Models within this group: "
            let models = rawDesc.map { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : $0 }
            var fiveHour: CodexWindow?
            var week: CodexWindow?
            for bucket in (raw["buckets"] as? [[String: Any]]) ?? [] {
                guard let windowName = bucket["window"] as? String,
                      windowName == "5h" || windowName == "weekly",
                      let resetStr = bucket["resetTime"] as? String,
                      let resetAt = parseISO8601(resetStr) else { continue }
                // Protobuf JSON omits zero values, so a missing remainingFraction means 0 (used up).
                let fraction = (bucket["remainingFraction"] as? NSNumber)?.doubleValue ?? 0
                let clamped = max(0, min(1, fraction))
                let seconds: Double = windowName == "5h" ? 18000 : 604800
                let window = CodexWindow(usedPercent: (1 - clamped) * 100, seconds: seconds, resetAt: resetAt)
                if windowName == "5h" { fiveHour = window } else { week = window }
            }
            return AGGroup(name: name, models: models, fiveHour: fiveHour, week: week)
        }
    }

    static func parseISO8601(_ string: String) -> Date? {
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        if let date = basic.date(from: string) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: string)
    }
}

@Observable @MainActor
final class AntigravityStore {
    static let shared = AntigravityStore()

    private(set) var status: AGStatus?
    private(set) var error: String?
    private(set) var refreshing = false
    private(set) var refreshedAt: Date?
    private(set) var live = false

    private static let cacheFile = "antigravity-quota.json"
    private var loop: Task<Void, Never>?

    private init() {
        status = Disk.read(AGStatus.self, Self.cacheFile)
    }

    func activate() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refreshAll()
                try? await Task.sleep(for: .seconds(CodexStore.refreshEvery))
            }
        }
    }

    func deactivate() { loop?.cancel(); loop = nil }

    func refreshAll() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        switch await AGLocal.fetch() {
        case .success(let fetched):
            status = fetched
            Disk.write(fetched, Self.cacheFile)
            live = true
            error = nil
            refreshedAt = fetched.readAt
        case .failure(let err):
            live = false
            error = err.message
        }
    }
}
