import SwiftUI

/// What the recorder's /traffic answers: the server's per-proxy byte counters (server/traffic), kept across reboots.
/// Days are Hong Kong days, as the server counts them.
struct ProxyTraffic: Decodable, Equatable {
    struct Proxy: Decodable, Equatable { var id: Int; var name: String; var address: String }
    struct Bytes: Decodable, Equatable {
        var up: Int64 = 0
        var down: Int64 = 0
        var sum: Int64 { up + down }
        static func + (a: Bytes, b: Bytes) -> Bytes { Bytes(up: a.up + b.up, down: a.down + b.down) }
    }
    var since: String?
    var savedAt: String?
    var proxies: [Proxy]
    var total: [String: Bytes]
    var daily: [String: [String: Bytes]]

    enum Span: Int, CaseIterable {
        case today = 1, week = 7, month = 30, all = 0
        var title: String { switch self { case .today: "今日"; case .week: "7 天"; case .month: "30 天"; case .all: "累计" } }
    }

    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Hong_Kong")!
        return c
    }()

    private static let dayKey: DateFormatter = {
        let f = DateFormatter()
        f.calendar = calendar; f.timeZone = calendar.timeZone
        f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    /// One proxy's bytes over the span, ending today.
    func bytes(_ id: Int, _ span: Span, now: Date = Date()) -> Bytes {
        let key = String(id)
        guard span != .all else { return total[key] ?? Bytes() }
        let today = Self.calendar.startOfDay(for: now)
        return (0..<span.rawValue).reduce(Bytes()) { sum, back in
            guard let day = Self.calendar.date(byAdding: .day, value: -back, to: today) else { return sum }
            return sum + (daily[Self.dayKey.string(from: day)]?[key] ?? Bytes())
        }
    }

    /// When counting began, as 12-14 12:44.
    var sinceText: String? {
        guard let since, let date = ISO8601DateFormatter().date(from: since) else { return nil }
        let f = DateFormatter()
        f.timeZone = Self.calendar.timeZone; f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    /// 412 MB, 1.86 GB: binary units, as the server's own `proxy-traffic` prints them.
    static func text(_ bytes: Int64) -> String {
        let n = Double(bytes)
        switch n {
        case ..<1024: return "\(bytes) B"
        case ..<(1024 * 1024): return String(format: "%.0f KB", n / 1024)
        case ..<(1024 * 1024 * 1024):
            let mb = n / 1024 / 1024
            return String(format: mb < 100 ? "%.1f MB" : "%.0f MB", mb)
        default: return String(format: "%.2f GB", n / 1024 / 1024 / 1024)
        }
    }
}

/// 概览's 代理流量: one row per proxy, what went up to it and came back down over the chosen span, with a hairline
/// against the busiest one. Only while the server has counters.
struct ProxyTrafficPanel: View {
    @AppStorage("site.traffic.span") private var spanRaw = ProxyTraffic.Span.week.rawValue
    private var admin = AdminStore.shared

    var body: some View {
        if let traffic = admin.traffic, !traffic.proxies.isEmpty {
            panel(traffic)
        }
    }

    private func panel(_ traffic: ProxyTraffic) -> some View {
        let span = ProxyTraffic.Span(rawValue: spanRaw) ?? .week
        let rows = traffic.proxies
            .map { proxy in (proxy: proxy, bytes: traffic.bytes(proxy.id, span), accounts: admin.accounts.filter { $0.proxyID == proxy.id }.count) }
            .sorted { ($0.bytes.sum, -$0.proxy.id) > ($1.bytes.sum, -$1.proxy.id) }
        let top = rows.first?.bytes.sum ?? 0
        let sum = rows.reduce(Int64(0)) { $0 + $1.bytes.sum }
        return VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "代理流量", note: sum > 0 ? ProxyTraffic.text(sum) : nil) {
                HStack(spacing: 12) {
                    ForEach(ProxyTraffic.Span.allCases, id: \.self) { option in
                        let on = option == span
                        Button(option.title) { spanRaw = option.rawValue }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? Color.primary : Color.secondary)
                    }
                }
            }
            SiteSheet {
                HStack(spacing: 12) {
                    Text("代理").frame(maxWidth: .infinity, alignment: .leading)
                    Text("上传").frame(width: 72, alignment: .trailing)
                    Text("下载").frame(width: 72, alignment: .trailing)
                    Color.clear.frame(width: 70, height: 1)
                    Text("合计").frame(width: 64, alignment: .trailing)
                }
                .font(.system(size: 10.5)).foregroundStyle(.secondary)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 8)
                ForEach(rows, id: \.proxy.id) { row in
                    Hairline()
                    line(row.proxy, row.bytes, accounts: row.accounts, share: top > 0 ? Double(row.bytes.sum) / Double(top) : 0)
                }
            }
            Text(["自 \(traffic.sinceText ?? "—") 记录", "服务器到代理之间的流量，约 5 分钟更新一次"].joined(separator: " · "))
                .font(.system(size: 10.5)).foregroundStyle(.tertiary).monospacedDigit()
                .padding(.horizontal, 2).padding(.top, 7)
        }
    }

    private func line(_ proxy: ProxyTraffic.Proxy, _ bytes: ProxyTraffic.Bytes, accounts: Int, share: Double) -> some View {
        let idle = bytes.sum == 0
        return HStack(alignment: .center, spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(proxy.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    .foregroundStyle(idle && accounts == 0 ? Color.secondary : Color.primary)
                Text("#\(proxy.id) · " + (accounts > 0 ? "\(accounts) 个账号" : "没有账号"))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            amount("arrow.up", bytes.up, Color(red: 0.55, green: 0.36, blue: 0.96)).frame(width: 72, alignment: .trailing)
            amount("arrow.down", bytes.down, Color(red: 0.16, green: 0.66, blue: 0.36)).frame(width: 72, alignment: .trailing)
            TrafficShare(fraction: share).frame(width: 70).opacity(idle ? 0 : 1)
            Text(idle ? "0" : ProxyTraffic.text(bytes.sum)).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(idle ? Color.secondary : Color.primary)
                .frame(width: 64, alignment: .trailing)
        }
        .monospacedDigit()
        .padding(.horizontal, 14).padding(.vertical, 9)
        .help("\(proxy.address) · 上传 \(bytes.up.formatted()) 字节 · 下载 \(bytes.down.formatted()) 字节")
    }

    @ViewBuilder private func amount(_ symbol: String, _ value: Int64, _ tint: Color) -> some View {
        if value == 0 {
            Text("—").font(.system(size: 11.5)).foregroundStyle(.tertiary)
        } else {
            HStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 9, weight: .semibold)).foregroundStyle(tint)
                Text(ProxyTraffic.text(value)).font(.system(size: 11.5)).lineLimit(1)
            }
        }
    }
}

/// A proxy's share of the busiest one, as a hairline (the same as 用户's).
private struct TrafficShare: View {
    let fraction: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.07))
                Capsule().fill(Color.primary.opacity(0.55)).frame(width: max(geo.size.width * min(1, fraction), 2))
            }
        }
        .frame(height: 3)
    }
}
