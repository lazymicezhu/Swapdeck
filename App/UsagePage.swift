import AppKit
import SwiftUI

/// 用量: what every line cost over today / 7 / 30 days, which models it went to and how the tokens split.
/// Double-clicking 30 天 turns it into 全部 (everything on record, weekly bars); a click goes back.
/// Money is in US dollars throughout: relays by their own ratio (a yuan-billed one at Settings' rate),
/// Codex accounts and Antigravity at their API-price estimate.
/// Models and tokens come from the local logs (Claude Code's session records, Codex's rollouts); a model's
/// amount is its share at list price of what the lines actually charged in that range.
struct UsagePage: View {
    enum Scope: String, CaseIterable, Identifiable { case all = "全部", claude = "Claude", codex = "Codex", agy = "AGY"; var id: Self { self } }
    enum Range: Int, CaseIterable, Identifiable {
        case all = 0, today = 1, week = 7, month = 30
        var id: Self { self }
        var label: String { self == .all ? "全部" : self == .today ? "今日" : "\(rawValue) 天" }
    }

    @State private var scope = Scope.all
    @State private var range = Range.today
    private let claude = ClaudeStore.shared
    private let codex = CodexStore.shared
    private let antigravity = AntigravityStore.shared
    private let usage = UsageStore.shared
    private static let agyLineID = UUID(uuidString: "A6700000-0000-0000-0000-000000000001")!

    /// One relay or account: its colour, US dollars per day for every day on record, and the last 30 of them (oldest first).
    struct Line: Identifiable {
        enum Side: Equatable { case claude, codex, agy }
        let id: UUID
        let name: String
        let note: String
        let side: Side
        let all: [String: Double]
        let days: [Double]
        let color: Color

        func total(_ range: Range) -> Double {
            range == .all ? all.values.reduce(0, +) : days.suffix(range.rawValue).reduce(0, +)
        }
    }

    private var lines: [Line] {
        let rate = Prefs.shared.cnyPerUSD
        var out: [(UUID, String, String, Line.Side, [String: Double])] = []
        for provider in claude.providers {
            out.append((provider.id, provider.displayName, provider.subscription == true || claude.quotas[provider.id] != nil ? "订阅" : "中转", .claude,
                        usage.daily(relay: provider.id, ratio: provider.usd(1, cnyPerUSD: rate))))
        }
        for profile in codex.profiles {
            switch profile.kind {
            case .official:
                out.append((profile.id, profile.displayName, "订阅", .codex, usage.daily(account: profile.accountID)))
            case .relay:
                out.append((profile.id, profile.displayName, "中转", .codex, usage.daily(relay: profile.id, ratio: profile.usd(1, cnyPerUSD: rate))))
            }
        }
        if antigravity.status != nil || !usage.agyDaily.isEmpty {
            out.append((Self.agyLineID, antigravity.status?.email ?? "Antigravity", "订阅", .agy, usage.agyDaily))
        }
        let today = Calendar.current.startOfDay(for: Date())
        let last30 = (0..<30).map { UsageStore.dayKey(Calendar.current.date(byAdding: .day, value: $0 - 29, to: today)!) }
        return out.enumerated().map { index, line in
            Line(id: line.0, name: line.1, note: line.2, side: line.3, all: line.4,
                 days: last30.map { line.4[$0] ?? 0 }, color: UsageColors.line(index))
        }
    }

    /// "2026-05-13" → that local day.
    static func date(_ key: String) -> Date? {
        let parts = key.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }

    private var scoped: [Line] {
        lines.filter {
            switch scope {
            case .all: true
            case .claude: $0.side == .claude
            case .codex: $0.side == .codex
            case .agy: $0.side == .agy
            }
        }
    }

    /// The day keys in range, newest first (nil: every day).
    private var dayKeys: [String]? {
        guard range != .all else { return nil }
        let today = Calendar.current.startOfDay(for: Date())
        return (0..<range.rawValue).map { UsageStore.dayKey(Calendar.current.date(byAdding: .day, value: -$0, to: today)!) }
    }

    private func total(_ line: Line) -> Double { line.total(range) }

    var body: some View {
        let lines = scoped
        ScrollView {
            VStack(spacing: 12) {
                // Every card keeps one height whatever the data, scope or range, so nothing on the page moves.
                SpendCard(lines: lines, range: range)
                // Under the card, each half of the row, every segment the same width: they never shift as the labels change.
                HStack(spacing: 8) {
                    Segments(items: Scope.allCases, selection: $scope) { $0.rawValue }
                    // 全部 lives in 30 天's place, so the switch stays three wide.
                    Segments(items: [Range.today, .week, .month],
                             selection: Binding(get: { range == .all ? .month : range }, set: { range = $0 }),
                             title: { $0 == .month && range == .all ? Range.all.label : $0.label },
                             hint: { $0 == .month ? (range == .all ? "单击回到 30 天" : "双击查看全部") : nil },
                             doubleClick: { if $0 == .month { withAnimation(.snappy(duration: 0.2)) { range = .all } } })
                        .frame(width: 132)
                }
                ModelCard(rows: modelRows(lines), range: range.label)
                TokenCard(tokens: tokens, range: range.label)
            }
            .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, WindowManager.dockClear)
        }
        .scrollIndicators(.never)
        // The token scans run on RefreshClock's beat (with each store's refreshAll), not on opening the page.
    }

    // MARK: Models and tokens

    private func sum(_ days: ModelDays) -> [String: TokenDay] {
        var out: [String: TokenDay] = [:]
        for key in dayKeys ?? Array(days.keys) { for (model, t) in days[key] ?? [:] { out[model, default: TokenDay()] += t } }
        return out
    }

    private var claudeTokens: [String: TokenDay] { scope == .all || scope == .claude ? sum(usage.claudeModels) : [:] }

    private var codexTokens: [String: TokenDay] {
        guard scope == .all || scope == .codex else { return [:] }
        var out: [String: TokenDay] = [:]
        for days in usage.codexModels.values { for (model, t) in sum(days) { out[model, default: TokenDay()] += t } }
        return out
    }

    private var agyTokens: [String: TokenDay] { scope == .all || scope == .agy ? sum(usage.agyModels) : [:] }

    private var tokens: TokenDay {
        (Array(claudeTokens.values) + Array(codexTokens.values) + Array(agyTokens.values)).reduce(TokenDay(), +)
    }

    /// Each side's spend split over its models by their list-price share.
    private func modelRows(_ lines: [Line]) -> [(String, Double)] {
        func split(_ models: [String: TokenDay], spend: Double) -> [(String, Double)] {
            let listed = models.values.reduce(0) { $0 + $1.usd }
            guard listed > 0, spend > 0 else { return [] }
            return models.filter { $0.value.usd > 0 }.map { ($0.key, $0.value.usd / listed * spend) }
        }
        let claudeSpend = lines.filter { $0.side == .claude }.reduce(0) { $0 + total($1) }
        let codexSpend = lines.filter { $0.side == .codex }.reduce(0) { $0 + total($1) }
        let agySpend = lines.filter { $0.side == .agy }.reduce(0) { $0 + total($1) }
        var merged: [String: Double] = [:]
        for (model, amount) in split(claudeTokens, spend: claudeSpend) + split(codexTokens, spend: codexSpend) + split(agyTokens, spend: agySpend) {
            merged[model, default: 0] += amount
        }
        return merged.map { ($0.key, $0.value) }.sorted { $0.1 > $1.1 }
    }
}

// MARK: Pieces

enum UsageColors {
    private static let all: [Color] = [
        Color(light: 0x2F6BFF, dark: 0x5B8CFF), Color(light: 0xE8915B, dark: 0xF0A06A), Color(light: 0x46A07A, dark: 0x5BBE90),
        Color(light: 0x9B7BE0, dark: 0xB095F0), Color(light: 0xD9608F, dark: 0xE97AA5), Color(light: 0x2E9FB0, dark: 0x4EC0CF),
    ]
    static func line(_ index: Int) -> Color { all[index % all.count] }
}

enum TokenFmt {
    static func count(_ n: Double) -> String {
        if n >= 100_000_000 { return String(format: "%.2f 亿", n / 100_000_000) }
        if n >= 10_000 { return (n / 10_000).formatted(.number.precision(.fractionLength(0)).grouping(.automatic)) + " 万" }
        return n.formatted(.number.precision(.fractionLength(0)))
    }
}

/// A small capsule switch, in the window's own greys.
struct Segments<Item: Hashable>: View {
    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String
    var hint: (Item) -> String? = { _ in nil }
    var doubleClick: ((Item) -> Void)?

    var body: some View {
        HStack(spacing: 2) {
            ForEach(items, id: \.self) { item in
                let on = item == selection
                Button {
                    // A Button swallows a double-tap gesture laid over it; the click's own count tells instead, so a
                    // single click is never held back waiting for a second.
                    if let doubleClick, (NSApp.currentEvent?.clickCount ?? 1) >= 2 {
                        doubleClick(item)
                    } else {
                        withAnimation(.snappy(duration: 0.2)) { selection = item }
                    }
                } label: {
                    Text(title(item))
                        .font(.system(size: 11.5, weight: on ? .semibold : .regular))
                        .foregroundStyle(on ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(on ? Palette.back : Color.clear).shadow(color: .black.opacity(on ? 0.08 : 0), radius: 1, y: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .help(hint(item) ?? "")
            }
        }
        .padding(2)
        .frame(maxWidth: .infinity)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}

/// Ring of parts, each a fraction of the whole, with a small gap between them.
private struct Ring: View {
    let parts: [(Double, Color)]
    var width: CGFloat = 11

    var body: some View {
        let total = max(parts.reduce(0) { $0 + $1.0 }, 0.000001)
        let gap = parts.filter { $0.0 > 0 }.count > 1 ? 0.006 : 0
        ZStack {
            Circle().stroke(Color.primary.opacity(0.06), lineWidth: width)
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                let start = parts[..<index].reduce(0) { $0 + $1.0 } / total
                let end = start + part.0 / total
                if part.0 > 0 {
                    Circle()
                        .trim(from: start, to: max(start + 0.002, end - gap))
                        .stroke(part.1, style: StrokeStyle(lineWidth: width, lineCap: .butt))
                }
            }
        }
        .rotationEffect(.degrees(-90))
        .padding(width / 2)
    }
}

/// Ink card: the range's total, a ring and legend by line, and bars stacked by line — 30 days, or for 全部 every
/// week on record (every month past 60 weeks). Pointing at a bar turns the top of the card into that day or week:
/// its total, Claude and Codex apart, and the ring and legend for it.
private struct SpendCard: View {
    let lines: [UsagePage.Line]
    let range: UsagePage.Range
    @State private var hovered: Int?

    /// The legend always has room for this many rows; more lines fold their tail into one 其他 row.
    static let legendRows = 5

    struct Bucket {
        /// For the title when pointed at.
        let label: String
        /// For the axis.
        let short: String
        /// Per line, in the lines' order.
        let values: [Double]
        let inRange: Bool
    }

    /// The first day any line spent something on.
    private var firstDay: Date? {
        lines.flatMap { $0.all.filter { $0.value > 0 }.keys }.min().flatMap(UsagePage.date)
    }

    private var monthly: Bool {
        guard range == .all, let first = firstDay else { return false }
        return (Calendar.current.dateComponents([.day], from: first, to: Date()).day ?? 0) > 60 * 7
    }

    private var buckets: [Bucket] {
        let cal = Calendar.current
        guard range == .all else {
            return (0..<30).map { day in
                Bucket(label: Self.dayLabel(day), short: Self.dayLabel(day), values: lines.map { $0.days[day] },
                       inRange: day >= 30 - range.rawValue)
            }
        }
        let today = cal.startOfDay(for: Date())
        let unit: Calendar.Component = monthly ? .month : .weekOfYear
        func next(_ d: Date) -> Date { monthly ? cal.date(byAdding: .month, value: 1, to: d)! : cal.date(byAdding: .day, value: 7, to: d)! }
        var start = cal.dateInterval(of: unit, for: firstDay ?? today)!.start
        var out: [Bucket] = []
        while start <= today {
            let end = next(start)
            let lo = UsageStore.dayKey(start), hi = UsageStore.dayKey(end)
            let values = lines.map { line in line.all.reduce(0) { $1.key >= lo && $1.key < hi ? $0 + $1.value : $0 } }
            let current = end > today
            let label: String
            if monthly {
                label = current ? "本月" : start.formatted(.dateTime.year().month())
            } else if current {
                label = "本周"
            } else {
                let last = cal.date(byAdding: .day, value: -1, to: end)!
                let sameMonth = cal.component(.month, from: start) == cal.component(.month, from: last)
                label = start.formatted(.dateTime.month().day()) + "–" + (sameMonth ? "\(cal.component(.day, from: last))日" : last.formatted(.dateTime.month().day()))
            }
            out.append(Bucket(label: label, short: current ? label : start.formatted(monthly ? .dateTime.month() : .dateTime.month().day()),
                              values: values, inRange: true))
            start = end
        }
        return out
    }

    private var title: String {
        switch range {
        case .today: "今日花费"
        case .all: firstDay.map { "累计花费 · \($0.formatted(.dateTime.year().month().day())) 起" } ?? "累计花费"
        default: "\(range.rawValue) 天花费"
        }
    }

    var body: some View {
        let buckets = buckets
        let picked = hovered.flatMap { $0 < buckets.count ? $0 : nil }
        // Only lines that spent something in what is shown (the range, or the pointed-at bar).
        let shown = lines.enumerated().map { index, line in
            (line, picked.map { buckets[$0].values[index] } ?? line.total(range))
        }.filter { $0.1 > 0 }
        let total = shown.reduce(0) { $0 + $1.1 }
        // The ring and legend keep one height: if the card grew or shrank under the pointer, the bars would move away
        // from it and back, over and over; and the switches under the card would move away from a click.
        let rows = Self.legendRows
        let legendHeight = CGFloat(rows) * 16 + CGFloat(rows - 1) * 7
        let legend: [(name: String, note: String, color: Color, value: Double, id: String)] = {
            let all = shown.map { (name: $0.0.name, note: $0.0.note, color: $0.0.color, value: $0.1, id: $0.0.id.uuidString) }
            guard all.count > rows else { return all }
            let rest = all.dropFirst(rows - 1)
            return Array(all.prefix(rows - 1)) + [(name: "其他 \(rest.count) 个", note: "", color: Palette.inkMuted,
                                                    value: rest.reduce(0) { $0 + $1.value }, id: "rest")]
        }()
        VStack(alignment: .leading, spacing: 0) {
            Text(picked.map { "\(buckets[$0].label) 花费" } ?? title)
                .font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("$").font(.system(size: 16, weight: .medium)).foregroundStyle(Palette.inkMuted)
                Text(total.formatted(.number.precision(.fractionLength(2)).grouping(.automatic)))
                    .font(.system(size: 30, weight: .semibold)).kerning(-0.6).monospacedDigit()
            }
            .padding(.top, 2)
            Text(subline(shown: shown).isEmpty ? " " : subline(shown: shown))
                .font(.system(size: 11.5)).monospacedDigit().foregroundStyle(Palette.inkMuted)
                .lineLimit(1).minimumScaleFactor(0.85)
                .padding(.top, 2)
            HStack(spacing: 16) {
                Ring(parts: shown.map { ($0.1, $0.0.color) }).frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 7) {
                    if shown.isEmpty {
                        Text(picked == nil ? "这段时间没有花费" : range != .all ? "这天没有花费" : monthly ? "这个月没有花费" : "这周没有花费")
                            .font(.system(size: 12)).foregroundStyle(Palette.inkMuted)
                    }
                    ForEach(legend, id: \.id) { row in
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 2).fill(row.color).frame(width: 7, height: 7)
                            Text(row.name).lineLimit(1).truncationMode(.middle)
                            Text(row.note).font(.system(size: 10.5)).foregroundStyle(Palette.inkMuted).fixedSize()
                            Spacer(minLength: 4)
                            Text(Fmt.money(row.value, 2)).fontWeight(.semibold).monospacedDigit().fixedSize()
                        }
                        .frame(height: 16)
                    }
                }
                .font(.system(size: 12))
                .frame(maxWidth: .infinity, minHeight: legendHeight, maxHeight: legendHeight, alignment: .leading)
                .clipped()
            }
            .padding(.top, 14)
            chart(buckets, picked: picked)
            stylePicker
        }
        .foregroundStyle(Palette.inkText)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Palette.ink))
        .onChange(of: range) { hovered = nil }
    }

    // MARK: Chart styles (trial: several side by side, to pick one)

    enum ChartStyle: String, CaseIterable { case bars = "柱状", labeled = "标注", calendar = "日历", curve = "曲线", strip = "色带" }
    @AppStorage("usageChartStyle") private var style = ChartStyle.bars

    private var stylePicker: some View {
        HStack(spacing: 4) {
            ForEach(ChartStyle.allCases, id: \.self) { item in
                Button { withAnimation(.snappy(duration: 0.2)) { style = item; hovered = nil } } label: {
                    Text(item.rawValue)
                        .font(.system(size: 10.5, weight: item == style ? .semibold : .regular))
                        .foregroundStyle(item == style ? Palette.inkText : Palette.inkMuted)
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Capsule().fill(Palette.inkText.opacity(item == style ? 0.14 : 0)))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 12)
    }

    @ViewBuilder private func chart(_ buckets: [Bucket], picked: Int?) -> some View {
        switch style {
        case .bars: bars(buckets, picked: picked, labeled: false)
        case .labeled: bars(buckets, picked: picked, labeled: true)
        // The calendar is for days; 全部 (weeks or months) keeps the bars.
        case .calendar: if range == .all { bars(buckets, picked: picked, labeled: true) } else { calendar(buckets, picked: picked) }
        case .curve: curve(buckets, picked: picked)
        case .strip: strip(buckets, picked: picked)
        }
    }

    private func axis(_ buckets: [Bucket]) -> some View {
        let count = buckets.count
        return HStack {
            if count >= 3 {
                Text(buckets[0].short); Spacer(); Text(buckets[count / 2].short); Spacer()
            } else {
                Spacer()
            }
            Text(range == .all ? buckets[count - 1].short : "今天")
        }
        .font(.system(size: 10.5)).foregroundStyle(Palette.inkMuted)
    }

    private func hover(_ phase: HoverPhase, width: CGFloat, count: Int) {
        switch phase {
        case .active(let point): hovered = min(count - 1, max(0, Int(point.x / max(width, 1) * CGFloat(count))))
        case .ended: hovered = nil
        }
    }

    private func dim(_ index: Int, _ buckets: [Bucket], picked: Int?) -> Double {
        picked.map { $0 == index ? 1 : 0.3 } ?? (buckets[index].inRange ? 1 : 0.35)
    }

    /// A small light tag with the day and its amount, centred on x but kept inside the chart.
    private func tag(_ text: String, x: CGFloat, y: CGFloat, width: CGFloat) -> some View {
        let estimate = text.reduce(CGFloat(12)) { $0 + ($1.isASCII ? 5.8 : 10.2) }
        return Text(text)
            .font(.system(size: 10, weight: .semibold)).monospacedDigit()
            .foregroundStyle(Palette.ink)
            .fixedSize()
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Capsule().fill(Palette.inkText))
            .position(x: min(max(x, estimate / 2), width - estimate / 2), y: y)
            .allowsHitTesting(false)
    }

    /// 1 to 4 by where the value ranks among the days that spent something (0: nothing), so one huge day is
    /// just the darkest step and doesn't wash out the rest.
    private static func level(_ value: Double, _ busy: [Double]) -> Int {
        guard value > 0, !busy.isEmpty else { return 0 }
        return min(4, 1 + busy.filter { $0 < value }.count * 4 / busy.count)
    }

    private static func heat(_ level: Int) -> Color {
        level == 0 ? Palette.inkText.opacity(0.07) : Palette.link.opacity([0.24, 0.45, 0.68, 0.95][level - 1])
    }

    private static func short(_ value: Double) -> String {
        if value >= 1000 { return String(format: "$%.1fk", value / 1000) }
        if value >= 10 { return String(format: "$%.0f", value) }
        if value >= 0.1 { return String(format: "$%.1f", value) }
        return "<$0.1"
    }

    /// Stacked bars by line, on the capped scale. Labeled: a dashed daily-average line, and a tag over the pointed-at bar.
    private func bars(_ buckets: [Bucket], picked: Int?, labeled: Bool) -> some View {
        let sums = buckets.map { $0.values.reduce(0, +) }
        let top = Self.ceiling(sums)
        let count = buckets.count
        let shownDays = buckets.indices.filter { buckets[$0].inRange }
        // A single day (今日) has no average worth drawing.
        let average = shownDays.count < 2 ? 0 : shownDays.reduce(0) { $0 + sums[$1] } / Double(shownDays.count)
        return VStack(spacing: 7) {
            GeometryReader { geo in
              ZStack(alignment: .topLeading) {
                HStack(alignment: .bottom, spacing: count > 45 ? 1.5 : 2.5) {
                    ForEach(0..<count, id: \.self) { index in
                        let sum = sums[index]
                        let over = sum > top
                        let height = 60 * min(sum, top) / top
                        VStack(spacing: 0) {
                            ForEach(Array(lines.enumerated()).reversed(), id: \.element.id) { line, item in
                                let value = buckets[index].values[line]
                                if value > 0 {
                                    Rectangle().fill(item.color).frame(height: max(0.5, height * value / sum))
                                }
                            }
                        }
                        // A bar past the ceiling fades out at the top, so it reads as cut off rather than as exactly that tall.
                        .mask(LinearGradient(stops: [.init(color: .black.opacity(over ? 0.15 : 1), location: 0),
                                                     .init(color: .black, location: over ? 0.3 : 0)],
                                             startPoint: .top, endPoint: .bottom))
                        .frame(maxWidth: .infinity, minHeight: 2, alignment: .bottom)
                        .background(sums[index] == 0 ? Palette.inkText.opacity(0.12) : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: 1.5, style: .continuous))
                        .opacity(dim(index, buckets, picked: picked))
                    }
                }
                .frame(width: geo.size.width, height: 60, alignment: .bottom)
                if labeled {
                    if average > 0 {
                        let y = 60 - 60 * min(average, top) / top
                        Path { $0.move(to: CGPoint(x: 0, y: y)); $0.addLine(to: CGPoint(x: geo.size.width, y: y)) }
                            .stroke(Palette.inkText.opacity(0.45), style: StrokeStyle(lineWidth: 0.75, dash: [3, 3]))
                            .allowsHitTesting(false)
                        Text("日均 " + Self.short(average))
                            .font(.system(size: 9.5)).monospacedDigit().foregroundStyle(Palette.inkMuted)
                            .fixedSize()
                            .position(x: geo.size.width - 24, y: max(6, y - 7))
                            .opacity(picked == nil ? 1 : 0)
                            .allowsHitTesting(false)
                    }
                    if let picked {
                        let slot = geo.size.width / CGFloat(count)
                        let height = 60 * min(sums[picked], top) / top
                        tag("\(buckets[picked].label) \(Fmt.money(sums[picked], 2))",
                            x: slot * (CGFloat(picked) + 0.5), y: max(8, 60 - height - 10), width: geo.size.width)
                    }
                }
              }
              .frame(width: geo.size.width, height: 60)
              .contentShape(Rectangle())
              .onContinuousHover { hover($0, width: geo.size.width, count: count) }
            }
            .frame(height: 60)
            axis(buckets)
        }
        .padding(.top, 16)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    /// Month-style grid, Monday first: one cell a day, its shade by rank, the day of month and the amount written in.
    private func calendar(_ buckets: [Bucket], picked: Int?) -> some View {
        let sums = buckets.map { $0.values.reduce(0, +) }
        let busy = sums.filter { $0 > 0 }
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let count = buckets.count
        let first = cal.date(byAdding: .day, value: 1 - count, to: today)!
        let offset = (cal.component(.weekday, from: first) + 5) % 7
        let rows = (offset + count + 6) / 7
        return VStack(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(["一", "二", "三", "四", "五", "六", "日"], id: \.self) { Text($0).frame(maxWidth: .infinity) }
            }
            .font(.system(size: 10)).foregroundStyle(Palette.inkMuted)
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 4) {
                    ForEach(0..<7, id: \.self) { column in
                        let index = row * 7 + column - offset
                        if index >= 0 && index < count {
                            let date = cal.date(byAdding: .day, value: index - count + 1, to: today)!
                            let day = cal.component(.day, from: date)
                            let level = Self.level(sums[index], busy)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(day == 1 ? "\(cal.component(.month, from: date))/1" : "\(day)")
                                    .font(.system(size: 9)).foregroundStyle(Palette.inkText.opacity(level >= 3 ? 0.75 : 0.5))
                                Spacer(minLength: 0)
                                Text(sums[index] > 0 ? Self.short(sums[index]) : " ")
                                    .font(.system(size: 10, weight: .semibold)).monospacedDigit()
                                    .lineLimit(1).minimumScaleFactor(0.7)
                            }
                            .padding(.horizontal, 4).padding(.vertical, 3)
                            .frame(maxWidth: .infinity, alignment: .leading).frame(height: 30)
                            .background(RoundedRectangle(cornerRadius: 4, style: .continuous).fill(Self.heat(level)))
                            .overlay {
                                if index == count - 1 {
                                    RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(Palette.inkText.opacity(0.7), lineWidth: 1)
                                }
                            }
                            .opacity(picked.map { $0 == index ? 1 : 0.55 } ?? (buckets[index].inRange ? 1 : 0.35))
                            .onHover { if $0 { hovered = index } }
                        } else {
                            Color.clear.frame(maxWidth: .infinity).frame(height: 30)
                        }
                    }
                }
            }
        }
        .padding(.top, 14)
        .onHover { if !$0 { hovered = nil } }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    /// One smooth line of the day totals on the capped scale, softly filled; pointing drops a guide and a tag.
    private func curve(_ buckets: [Bucket], picked: Int?) -> some View {
        let sums = buckets.map { $0.values.reduce(0, +) }
        let top = Self.ceiling(sums)
        let count = buckets.count
        let firstShown = buckets.firstIndex { $0.inRange } ?? 0
        return VStack(spacing: 7) {
            GeometryReader { geo in
                let width = geo.size.width, height: CGFloat = 60
                let slot = width / CGFloat(max(count, 1))
                let points = (0..<count).map { CGPoint(x: slot * (CGFloat($0) + 0.5), y: height - 2 - (height - 6) * min(sums[$0], top) / top) }
                let line = Path { path in
                    guard let start = points.first else { return }
                    path.move(to: start)
                    for i in 1..<max(points.count, 1) where i < points.count {
                        let mid = CGPoint(x: (points[i - 1].x + points[i].x) / 2, y: (points[i - 1].y + points[i].y) / 2)
                        path.addQuadCurve(to: mid, control: points[i - 1])
                    }
                    if let last = points.last { path.addLine(to: last) }
                }
                ZStack(alignment: .topLeading) {
                    Path { path in
                        path.addPath(line)
                        path.addLine(to: CGPoint(x: points.last?.x ?? 0, y: height))
                        path.addLine(to: CGPoint(x: points.first?.x ?? 0, y: height))
                        path.closeSubpath()
                    }
                    .fill(LinearGradient(colors: [Palette.link.opacity(0.45), Palette.link.opacity(0.02)], startPoint: .top, endPoint: .bottom))
                    line.stroke(Palette.link, style: StrokeStyle(lineWidth: 1.6, lineCap: .round, lineJoin: .round))
                    // Days past the ceiling: a small hollow ring where the line is held down.
                    ForEach(0..<count, id: \.self) { index in
                        if sums[index] > top {
                            Circle().strokeBorder(Palette.link, lineWidth: 1.2).background(Circle().fill(Palette.ink))
                                .frame(width: 6, height: 6).position(points[index])
                        }
                    }
                    if firstShown > 0 {
                        Rectangle().fill(Palette.ink.opacity(0.65)).frame(width: slot * CGFloat(firstShown), height: height)
                    }
                    if let picked {
                        Path { $0.move(to: CGPoint(x: points[picked].x, y: 0)); $0.addLine(to: CGPoint(x: points[picked].x, y: height)) }
                            .stroke(Palette.inkText.opacity(0.3), lineWidth: 1)
                        Circle().fill(Palette.inkText).frame(width: 6, height: 6).position(points[picked])
                        tag("\(buckets[picked].label) \(Fmt.money(sums[picked], 2))",
                            x: points[picked].x, y: max(8, points[picked].y - 12), width: width)
                    }
                }
                .frame(width: width, height: height)
                .contentShape(Rectangle())
                .onContinuousHover { hover($0, width: width, count: count) }
            }
            .frame(height: 60)
            axis(buckets)
        }
        .padding(.top, 16)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    /// One row of cells, a day each, shaded by rank like the calendar but as thin as the axis allows.
    private func strip(_ buckets: [Bucket], picked: Int?) -> some View {
        let sums = buckets.map { $0.values.reduce(0, +) }
        let busy = sums.filter { $0 > 0 }
        let count = buckets.count
        return VStack(spacing: 7) {
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    HStack(spacing: count > 45 ? 1.5 : 2.5) {
                        ForEach(0..<count, id: \.self) { index in
                            RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                .fill(Self.heat(Self.level(sums[index], busy)))
                                .frame(maxWidth: .infinity)
                                .frame(height: 26)
                                .overlay {
                                    if picked == index {
                                        RoundedRectangle(cornerRadius: 2.5, style: .continuous).strokeBorder(Palette.inkText, lineWidth: 1)
                                    }
                                }
                                .opacity(picked.map { $0 == index ? 1 : 0.55 } ?? (buckets[index].inRange ? 1 : 0.35))
                        }
                    }
                    .frame(width: geo.size.width, height: 26)
                    .offset(y: 26)
                    if let picked {
                        let slot = geo.size.width / CGFloat(count)
                        tag("\(buckets[picked].label) \(Fmt.money(sums[picked], 2))", x: slot * (CGFloat(picked) + 0.5), y: 12, width: geo.size.width)
                    } else {
                        HStack(spacing: 3) {
                            Text("少")
                            ForEach(0..<5, id: \.self) { RoundedRectangle(cornerRadius: 2).fill(Self.heat($0)).frame(width: 9, height: 9) }
                            Text("多")
                        }
                        .font(.system(size: 9.5)).foregroundStyle(Palette.inkMuted)
                        .frame(width: geo.size.width, alignment: .trailing)
                        .offset(y: 6)
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: geo.size.width, height: 60, alignment: .topLeading)
                .contentShape(Rectangle())
                .onContinuousHover { hover($0, width: geo.size.width, count: count) }
            }
            .frame(height: 60)
            axis(buckets)
        }
        .padding(.top, 16)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    /// Where the bars top out. One freak day shouldn't flatten all the others, so the scale stops a little above
    /// the 90th-percentile day; taller bars reach the top and fade there (their real figure shows on hover).
    private static func ceiling(_ sums: [Double]) -> Double {
        let peak = max(sums.max() ?? 0, 0.000001)
        let busy = sums.filter { $0 > 0 }.sorted()
        guard busy.count >= 5 else { return peak }
        let cap = busy[Int((Double(busy.count - 1) * 0.9).rounded())] * 1.2
        return peak > cap * 1.25 ? cap : peak
    }

    /// Claude, Codex and AGY apart (the sides in view), for the range or the pointed-at bar.
    private func subline(shown: [(UsagePage.Line, Double)]) -> String {
        let claude = shown.filter { $0.0.side == .claude }.reduce(0) { $0 + $1.1 }
        let codex = shown.filter { $0.0.side == .codex }.reduce(0) { $0 + $1.1 }
        let agy = shown.filter { $0.0.side == .agy }.reduce(0) { $0 + $1.1 }
        let sides = [
            (lines.contains { $0.side == .claude }, "Claude \(Fmt.money(claude, 2))"),
            (lines.contains { $0.side == .codex }, "Codex \(Fmt.money(codex, 2))"),
            (lines.contains { $0.side == .agy }, "AGY \(Fmt.money(agy, 2))"),
        ]
        return sides.filter(\.0).map(\.1).joined(separator: " · ")
    }

    private static func dayLabel(_ day: Int) -> String {
        if day == 29 { return "今天" }
        if day == 28 { return "昨天" }
        let date = Calendar.current.date(byAdding: .day, value: day - 29, to: Date())!
        return date.formatted(.dateTime.month().day().weekday(.abbreviated))
    }
}

struct PlainCard<Content: View>: View {
    let title: String
    let detail: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .padding(.bottom, 6)
            content
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Palette.back))
    }
}

/// Top three models by amount, the rest folded into one row. Always four rows tall: missing rows keep their space
/// and an empty range says so in the middle, so the card never changes height.
private struct ModelCard: View {
    let rows: [(String, Double)]
    let range: String
    static let slots = 4

    static func percent(_ share: Double) -> String {
        share > 0 && share < 0.005 ? "<1%" : "\(Int((share * 100).rounded()))%"
    }

    var body: some View {
        let total = max(rows.reduce(0) { $0 + $1.1 }, 0.000001)
        let shown: [(String, Double)] = rows.count > Self.slots
            ? Array(rows.prefix(Self.slots - 1)) + [("其他 \(rows.count - Self.slots + 1) 个", rows.dropFirst(Self.slots - 1).reduce(0) { $0 + $1.1 })]
            : rows
        PlainCard(title: "模型", detail: range) {
            VStack(spacing: 0) {
                ForEach(0..<Self.slots, id: \.self) { index in
                    let row = index < shown.count ? shown[index] : ("—", 0)
                    let present = index < shown.count
                    if index > 0 { Divider().opacity(present ? 0.6 : 0) }
                    VStack(spacing: 6) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(row.0).font(.system(size: 12.5)).lineLimit(1)
                            Spacer(minLength: 6)
                            Text(Fmt.money(row.1, 2)).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                            Text(Self.percent(row.1 / total)).font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
                                .frame(minWidth: 30, alignment: .trailing)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.primary.opacity(0.07))
                                Capsule().fill(Color.primary.opacity(0.8)).frame(width: geo.size.width * row.1 / total)
                            }
                        }
                        .frame(height: 4)
                    }
                    .padding(.vertical, 7)
                    .opacity(present ? 1 : 0)
                }
            }
            .overlay {
                if shown.isEmpty {
                    Text("没有记录").font(.system(size: 12)).foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Ring of the four kinds of tokens, the cache hit rate in the middle.
private struct TokenCard: View {
    let tokens: TokenDay
    let range: String

    var body: some View {
        let kinds: [(String, Double, Color)] = [
            ("缓存读取", tokens.cacheRead, UsageColors.line(0)), ("缓存写入", tokens.cacheWrite, UsageColors.line(1)),
            ("输出", tokens.output, UsageColors.line(2)), ("输入", tokens.input, UsageColors.line(3)),
        ]
        let all = kinds.reduce(0) { $0 + $1.1 }
        let prompt = tokens.cacheRead + tokens.cacheWrite + tokens.input
        PlainCard(title: "Token", detail: all > 0 ? "\(range) · \(TokenFmt.count(all))" : range) {
            // With nothing on record the ring stays, empty, so the card keeps its height.
            HStack(spacing: 16) {
                ZStack {
                    Ring(parts: kinds.map { ($0.1, $0.2) }, width: 10)
                    VStack(spacing: 1) {
                        Text(prompt > 0 && all > 0 ? "\(Int((tokens.cacheRead / prompt * 100).rounded()))%" : "—")
                            .font(.system(size: 18, weight: .semibold)).monospacedDigit()
                        Text("缓存命中").font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 92, height: 92)
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(kinds, id: \.0) { kind in
                        HStack(spacing: 7) {
                            RoundedRectangle(cornerRadius: 2).fill(kind.2).frame(width: 7, height: 7)
                            Text(kind.0)
                            Spacer(minLength: 4)
                            Text(TokenFmt.count(kind.1)).fontWeight(.semibold).monospacedDigit()
                        }
                    }
                }
                .font(.system(size: 12))
            }
            .padding(.top, 6)
        }
    }
}
