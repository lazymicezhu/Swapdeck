import Foundation
import CoreLocation

/// Where a relay account's requests leave from (its proxy's exit, as sub2api's proxy test sees it) and that place's
/// time zone, so a Ciallo check claims the time zone and date of the IP it goes out from.
struct CheckExit: Codable, Hashable, Sendable {
    var ip: String
    var place: String
    var timezone: String
}

@MainActor
enum CheckExits {
    private enum Located: Sendable {
        case found(CheckExit)
        case failed(String)
    }

    private static var cache: [Int: (exit: CheckExit, at: Date)] = [:]
    /// An exit is tested again after this long: a rotating proxy can change country.
    private static let lifetime: TimeInterval = 30 * 60

    /// By account name. Accounts left out (no proxy, proxy down, place not found) are described in `problems`;
    /// the script uses the snapshot's own time zone for them.
    static func lookup(_ names: [String]) async -> (exits: [String: CheckExit], problems: [String]) {
        let accounts = AdminStore.shared.accounts
        var proxyOf: [String: Int] = [:], problems: [String] = []
        for name in names {
            guard let account = accounts.first(where: { $0.name == name }) else {
                problems.append("\(name)：服务器上没有这个账号"); continue
            }
            guard let proxy = account.proxyID else {
                problems.append("\(account.label)：没有代理，出口是服务器本身"); continue
            }
            proxyOf[name] = proxy
        }
        var located: [Int: Located] = [:]
        await withTaskGroup(of: (Int, Located).self) { group in
            for proxy in Set(proxyOf.values) { group.addTask { (proxy, await locate(proxy)) } }
            for await (proxy, result) in group { located[proxy] = result }
        }
        var exits: [String: CheckExit] = [:]
        for (name, proxy) in proxyOf {
            switch located[proxy] {
            case .found(let exit): exits[name] = exit
            case .failed(let why): problems.append("\(accounts.first { $0.name == name }?.label ?? name)：\(why)")
            case nil: break
            }
        }
        return (exits, problems)
    }

    private static func locate(_ proxy: Int) async -> Located {
        if let hit = cache[proxy], Date().timeIntervalSince(hit.at) < lifetime { return .found(hit.exit) }
        let data: [String: Any]
        switch await AdminStore.shared.api("admin/proxies/\(proxy)/test", method: "POST") {
        case .success(let value): data = value
        case .failure(let failure): return .failed("测不了代理出口（\(failure.message)）")
        }
        func text(_ key: String) -> String? { (data[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
        guard data["success"] as? Bool == true, let ip = text("ip_address") else {
            return .failed("代理不通（\(text("message") ?? "没有出口 IP")）")
        }
        let city = text("city"), region = text("region"), country = text("country")
        let place = [city, region, country].compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        guard let timezone = await timeZone(city: city, region: region, country: country) else {
            return .failed("出口 \(ip)（\(place.joined(separator: ", "))）对不上时区")
        }
        let exit = CheckExit(ip: ip, place: place.joined(separator: ", "), timezone: timezone)
        cache[proxy] = (exit, Date())
        return .found(exit)
    }

    /// Apple's geocoder on the place names (Chinese or English, as ip-api gives them), from the most precise down
    /// to region level. Never the country alone: for the US that would land on Chicago.
    private static func timeZone(city: String?, region: String?, country: String?) async -> String? {
        guard let country else { return nil }
        var queries: [String] = []
        for parts in [[city, region], [region], [city]] {
            let named = parts.compactMap { $0 }.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
            guard !named.isEmpty else { continue }
            let query = (named + [country]).joined(separator: ", ")
            if !queries.contains(query) { queries.append(query) }
        }
        for query in queries {
            if let zone = try? await CLGeocoder().geocodeAddressString(query).first?.timeZone?.identifier { return zone }
        }
        return nil
    }
}
