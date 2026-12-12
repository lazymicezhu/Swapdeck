import Foundation
import Security

/// The Lazymice relay (a sub2api site) as its admin sees it, plus the Swapdeck recorder and check service beside
/// it — the same calls the Mac app's AdminStore makes.
enum API {
    static let site = URL(string: "https://api.lazymicezhu.com")!
    /// The site wants an email; a plain user name gets this suffix, as in the Mac app.
    static let nameSuffix = "@lm.local"
    /// Groups and keys opened for checks carry this prefix.
    static let checkPrefix = "ciallo-"

    struct Failure: Error { var status: Int?; var message: String }
    struct Tokens { var access: String; var refresh: String? }
    enum LoginResult { case tokens(Tokens), needsCode(tempToken: String) }

    static func account(_ typed: String) -> String {
        let trimmed = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.contains("@") ? trimmed : trimmed + nameSuffix
    }

    static func shortName(_ account: String) -> String {
        account.lowercased().hasSuffix(nameSuffix) ? String(account.dropLast(nameSuffix.count)) : account
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        return URLSession(configuration: config)
    }()

    // MARK: Sign-in

    static func login(email: String, password: String) async -> Result<LoginResult, Failure> {
        switch await call("auth/login", body: ["email": email, "password": password]) {
        case .success(let data):
            if data["requires_2fa"] as? Bool == true, let temp = data["temp_token"] as? String { return .success(.needsCode(tempToken: temp)) }
            return tokens(data).map { .success(.tokens($0)) } ?? .failure(Failure(message: "登录响应无法解析"))
        case .failure(let failure): return .failure(failure)
        }
    }

    static func login2FA(tempToken: String, code: String) async -> Result<Tokens, Failure> {
        await call("auth/login/2fa", body: ["temp_token": tempToken, "totp_code": code]).flatMap(parseTokens)
    }

    static func refresh(_ refreshToken: String) async -> Result<Tokens, Failure> {
        await call("auth/refresh", body: ["refresh_token": refreshToken]).flatMap(parseTokens)
    }

    private static func parseTokens(_ data: [String: Any]) -> Result<Tokens, Failure> {
        tokens(data).map { .success($0) } ?? .failure(Failure(message: "登录响应无法解析"))
    }

    private static func tokens(_ data: [String: Any]) -> Tokens? {
        guard let access = data["access_token"] as? String, !access.isEmpty else { return nil }
        return Tokens(access: access, refresh: data["refresh_token"] as? String)
    }

    // MARK: Transport

    /// `/api/v1/<path>`; unwraps sub2api's `{code, message, data}` and turns its message into the error shown.
    static func call(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil, token: String? = nil) async -> Result<[String: Any], Failure> {
        var components = URLComponents(url: site.appendingPathComponent("api/v1/" + path), resolvingAgainstBaseURL: false)!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let method { request.httpMethod = method }
        if let body {
            request.httpMethod = method ?? "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch {
            return .failure(Failure(message: (error as? URLError)?.code == .timedOut ? "请求超时" : "连不上 \(site.host ?? "站点")"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        let message = (object?["reason"] as? String).flatMap { reasons[$0] }
            ?? (object?["message"] as? String).flatMap { $0.isEmpty || $0 == "success" ? nil : $0 }
        guard (200..<300).contains(status), (object?["code"] as? Int ?? 0) == 0 else {
            let fallback = status == 401 ? "登录已失效" : status == 429 ? "操作太频繁，稍后再试" : "HTTP \(status)"
            return .failure(Failure(status: status, message: message ?? fallback))
        }
        if let payload = object?["data"] as? [String: Any] { return .success(payload) }
        if let payload = object?["data"] as? [[String: Any]] { return .success(["items": payload]) }
        return .success(object ?? [:])
    }

    /// The recorder and check service, under /swapdeck/ on the same site, signed in by the admin's own token.
    static func swapdeck(_ path: String, method: String? = nil, query: [URLQueryItem]? = nil, body: Any? = nil, token: String) async -> Result<Data, Failure> {
        var request = swapdeckRequest(path, query: query, token: token)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let method { request.httpMethod = method }
        if let body {
            request.httpMethod = method ?? "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await session.data(for: request) } catch {
            return .failure(Failure(message: (error as? URLError)?.code == .timedOut ? "检测服务请求超时" : "连不上服务器上的检测服务"))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            let text = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            return .failure(Failure(status: status, message: text ?? (status == 401 ? "登录已失效" : "检测服务出错（HTTP \(status)）")))
        }
        return .success(data)
    }

    /// One check's events as the service sends them, one JSON object per line, from the `from`th on.
    static func checkEvents(job: String, from: Int, token: String) async throws -> (lines: AsyncLineSequence<URLSession.AsyncBytes>, status: Int) {
        let request = swapdeckRequest("checks/events", query: [URLQueryItem(name: "job", value: job), URLQueryItem(name: "from", value: String(from))], token: token)
        let (bytes, response) = try await streaming.bytes(for: request)
        return (bytes.lines, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private static func swapdeckRequest(_ path: String, query: [URLQueryItem]?, token: String) -> URLRequest {
        var components = URLComponents(url: site.appendingPathComponent("swapdeck/" + path), resolvingAgainstBaseURL: false)!
        components.queryItems = query
        var request = URLRequest(url: components.url!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// A check's events come slowly while a model thinks: a longer wait between bytes than ordinary calls get.
    private static let streaming: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 120
        return URLSession(configuration: config)
    }()

    private static let reasons = [
        "INVALID_CREDENTIALS": "账号或密码不对。",
        "USER_NOT_ACTIVE": "这个账号已被停用。",
        "ACCOUNT_NOT_FOUND": "服务器上已经没有这个账号。",
    ]

    // MARK: Values

    static func list(_ data: [String: Any]) -> [[String: Any]] { data["items"] as? [[String: Any]] ?? [] }

    static func int(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let d = value as? Double { return Int(d) }
        if let s = value as? String { return Int(s) }
        return nil
    }

    static func number(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let s = value as? String { return Double(s) }
        return nil
    }

    nonisolated(unsafe) private static let isoPlain = ISO8601DateFormatter()
    nonisolated(unsafe) private static let isoFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return f
    }()

    /// Strings already read, so a record's time is parsed once rather than on every redraw (the lists and lanes
    /// ask for hundreds of record times each time they draw).
    nonisolated(unsafe) private static var parsed: [String: Date?] = [:]
    private static let parsedLock = NSLock()

    /// An RFC 3339 string, or Unix seconds (or milliseconds).
    static func date(_ value: Any?) -> Date? {
        if let s = value as? String, !s.isEmpty {
            parsedLock.lock()
            let known = parsed[s]
            parsedLock.unlock()
            if let known { return known }
            var d = isoFraction.date(from: s) ?? isoPlain.date(from: s)
            if d == nil, let n = Double(s), n > 0 { d = Date(timeIntervalSince1970: n) }
            parsedLock.lock()
            if parsed.count > 20_000 { parsed.removeAll(keepingCapacity: true) }
            parsed[s] = .some(d)
            parsedLock.unlock()
            return d
        }
        if let n = number(value), n > 0 { return Date(timeIntervalSince1970: n > 1e12 ? n / 1000 : n) }
        return nil
    }

    static func iso(_ date: Date) -> String { isoPlain.string(from: date) }
}

/// The admin's tokens, in this phone's keychain. An install whose signature gives it no keychain (some
/// sideloading tools, an ad-hoc simulator build) keeps them in the app's own protected file instead.
enum Keychain {
    private static let service = "com.lazymice.swapdeck.phone"

    static func get(_ key: String) -> String? {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: key, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data { return String(data: data, encoding: .utf8) }
        return fallback()[key]
    }

    static func set(_ key: String, _ value: String?) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: key]
        SecItemDelete(base as CFDictionary)
        var file = fallback()
        file[key] = nil
        if let value {
            var add = base
            add[kSecValueData as String] = Data(value.utf8)
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            if SecItemAdd(add as CFDictionary, nil) != errSecSuccess { file[key] = value }
        }
        saveFallback(file)
    }

    private static var fallbackURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tokens.json")
    }

    private static func fallback() -> [String: String] {
        guard let data = try? Data(contentsOf: fallbackURL) else { return [:] }
        return (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
    }

    private static func saveFallback(_ file: [String: String]) {
        if file.isEmpty { try? FileManager.default.removeItem(at: fallbackURL); return }
        guard let data = try? JSONEncoder().encode(file) else { return }
        try? data.write(to: fallbackURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}
