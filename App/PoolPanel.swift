import SwiftUI
import AppKit
import Charts

/// 号池 on 概览: how many dollars the ChatGPT group's accounts can still serve right now out of what they hold,
/// what each coming 5-hour reset gives back, and what the whole server cost by hour or by day.
///
/// A window's dollars come from UsageHistory (what a full window cost, the middle of its past windows), falling back
/// to a rough figure for the plan. What an account can serve now is the smaller of its two windows' remainders.
struct PoolState {
    struct Refresh: Identifiable {
        var id: Int
        var at: Date
        var name: String
        var gain: Double
        var after: Double
    }

    var available: Double
    var total: Double
    var refreshes: [Refresh]

    /// Nil when the group has no account with quota windows.
    @MainActor init?(accounts: [ServerAccount], group: Int?, now: Date = Date()) {
        let pool = accounts.filter { a in
            (group.map { a.groupIDs.contains($0) } ?? true) && a.platform == "openai" && a.status == "active" && a.schedulable
                && (a.fiveHour != nil || a.sevenDay != nil)
        }
        guard !pool.isEmpty else { return nil }
        struct Slot { var name: String; var c5, c7, rem5, rem7: Double; var r5, r7: Date? }
        var slots = pool.map { a -> Slot in
            let records = UsageHistory.shared.records(for: a.id), rough = Self.rough(a.planType)
            let c5 = UsageEstimate(UsageCycle.cycles(records, \.fiveHour, now: now)).value ?? rough.five
            let c7 = UsageEstimate(UsageCycle.cycles(records, \.sevenDay, now: now)).value ?? rough.week
            // A window whose reset has passed (or that has not started) is whole.
            func left(_ w: ServerWindow?, _ full: Double) -> (Double, Date?) {
                guard let w, let reset = w.resetsAt, reset > now else { return (full, nil) }
                return (full * max(0, 1 - w.utilization / 100), reset)
            }
            let five = left(a.fiveHour, c5), week = left(a.sevenDay, c7)
            return Slot(name: a.label, c5: c5, c7: c7, rem5: five.0, rem7: week.0, r5: five.1, r7: week.1)
        }
        available = slots.reduce(0) { $0 + min($1.rem5, $1.rem7) }
        total = slots.reduce(0) { $0 + min($1.c5, $1.c7) }

        // The coming resets in order, as if nothing more were used: a 7-day reset still raises what later 5-hour
        // resets can give back, but only the 5-hour ones are listed. A window with nothing used gives nothing back.
        var events: [(at: Date, slot: Int, five: Bool)] = []
        for (i, s) in slots.enumerated() {
            if let r = s.r5 { events.append((r, i, true)) }
            if let r = s.r7 { events.append((r, i, false)) }
        }
        events.sort { $0.at < $1.at }
        var current = available
        var out: [Refresh] = []
        for e in events {
            let s = slots[e.slot]
            guard (e.five ? s.c5 - s.rem5 : s.c7 - s.rem7) >= 0.5 else { continue }
            let before = min(s.rem5, s.rem7)
            if e.five { slots[e.slot].rem5 = s.c5 } else { slots[e.slot].rem7 = s.c7 }
            let gain = min(slots[e.slot].rem5, slots[e.slot].rem7) - before
            current += gain
            guard e.five else { continue }
            out.append(Refresh(id: out.count, at: e.at, name: s.name, gain: gain, after: current))
            if out.count == 5 { break }
        }
        refreshes = out
    }

    /// What a window of a plan holds when its own history cannot tell yet.
    static func rough(_ plan: String?) -> (five: Double, week: Double) {
        switch plan?.lowercased() {
        case "team", "business", "enterprise": (24, 140)
        case "pro": (130, 700)
        default: (13, 70)
        }
    }
}

struct PoolPanel: View {
    private var admin = AdminStore.shared

    var body: some View {
        if let pool = PoolState(accounts: admin.accounts, group: admin.chatGPTGroupID) {
            VStack(alignment: .leading, spacing: 0) {
                SiteLabel(title: "号池")
                SiteSheet {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text(PoolText.money(pool.available)).font(.system(size: 26, weight: .semibold)).tracking(-0.5)
                            Text("/ \(PoolText.money(pool.total))").font(.system(size: 14, weight: .medium)).foregroundStyle(.secondary)
                        }
                        PoolBar(fraction: pool.total > 0 ? pool.available / pool.total : 0, height: 8)
                    }
                    .monospacedDigit()
                    .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 14)
                    if !pool.refreshes.isEmpty {
                        Hairline()
                        VStack(spacing: 8) {
                            ForEach(pool.refreshes) { RefreshLine(refresh: $0, total: pool.total) }
                        }
                        .padding(.horizontal, 14).padding(.vertical, 11)
                    }
                    Hairline()
                    PoolChart(hourly: admin.hourlyCost).padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
                }
            }
        }
    }
}

private enum PoolText {
    static func money(_ value: Double?) -> String {
        guard let value else { return "无" }
        return "$" + value.formatted(.number.precision(.fractionLength(1)).grouping(.automatic))
    }
    static func left(_ date: Date, now: Date = Date()) -> String {
        let minutes = max(0, Int(date.timeIntervalSince(now) / 60))
        let d = minutes / 1440, h = minutes % 1440 / 60, m = minutes % 60
        return d > 0 ? "\(d) 天 \(h) 小时后" : h > 0 ? "\(h) 小时 \(m) 分后" : "\(m) 分钟后"
    }
    static func day(_ date: Date) -> String { date.formatted(.dateTime.month(.defaultDigits).day()) }
}

private struct PoolBar: View {
    let fraction: Double
    var height: CGFloat = 5

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(Palette.link).frame(width: geo.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: height)
    }
}

/// $85.1 / $104.1 ━━━━━━━━━━━  +$13.7   1 小时 35 分后
private struct RefreshLine: View {
    let refresh: PoolState.Refresh
    let total: Double

    var body: some View {
        HStack(spacing: 12) {
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(PoolText.money(refresh.after)).fontWeight(.semibold)
                Text("/ \(PoolText.money(total))").foregroundStyle(.secondary)
            }
            .frame(width: 118, alignment: .leading)
            PoolBar(fraction: total > 0 ? refresh.after / total : 0)
            Text("+" + PoolText.money(refresh.gain)).fontWeight(.semibold).frame(width: 58, alignment: .trailing)
            Text(PoolText.left(refresh.at)).foregroundStyle(.secondary).lineLimit(1)
                .frame(width: 100, alignment: .trailing)
        }
        .font(.system(size: 12)).monospacedDigit()
    }
}

/// What the whole server cost: 日 is one calendar day by hour, 周 and 月 the last 7 or 30 days by day with today
/// last. ‹ › step back and forth a day at a time, as far back as the first hour with any use. The scale stays put while
/// stepping: it comes from all the hours (日) or days (周 / 月) read, not from the ones shown.
private struct PoolChart: View {
    let hourly: [Date: Double]
    @State private var span: Span = .day
    @State private var back = 0

    enum Span: String, CaseIterable, Identifiable {
        case day = "日", week = "周", month = "月"
        var id: String { rawValue }
        var days: Int { self == .day ? 1 : self == .week ? 7 : 30 }
    }

    struct Point: Identifiable {
        var start: Date
        var center: Date
        var cost: Double
        var id: Date { start }
    }

    private var calendar: Calendar { Calendar.current }

    var body: some View {
        let now = Date()
        let today = calendar.startOfDay(for: now)
        let first = hourly.keys.min().map { calendar.startOfDay(for: $0) } ?? today
        let available = max(0, calendar.dateComponents([.day], from: first, to: today).day ?? 0)
        let limit = max(0, available - (span.days - 1))
        let step = min(back, limit)
        let end = calendar.date(byAdding: .day, value: 1 - step, to: today)!
        let start = calendar.date(byAdding: .day, value: -span.days, to: end)!
        let all = points(today: today, first: first, now: now)
        let shown = all.filter { $0.start >= start && $0.start < end }
        // One point past each edge, so the line runs on to the edge while sliding.
        let drawn = all.filter { $0.center >= start.addingTimeInterval(-unit) && $0.center <= end.addingTimeInterval(unit) }
        let top = Self.scaleTop(all, hourly: span == .day)

        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                HStack(alignment: .top, spacing: 26) {
                    ForEach(Array(figures(shown, step: step, today: today, now: now).enumerated()), id: \.offset) { _, f in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(PoolText.money(f.0)).font(.system(size: 15, weight: .semibold))
                            Text(f.1).font(.system(size: 10.5)).foregroundStyle(.secondary)
                        }
                    }
                }
                .monospacedDigit()
                Spacer(minLength: 8)
                HStack(spacing: 12) {
                    ForEach(Span.allCases) { s in
                        Button(s.rawValue) {
                            span = s; back = 0
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: span == s ? .semibold : .regular))
                        .foregroundStyle(span == s ? Color.primary : Color.secondary)
                    }
                }
            }
            chart(drawn: drawn, shown: shown, start: start, end: end, top: top, today: today)
            HStack(spacing: 12) {
                stepButton("chevron.left", disabled: step >= limit) { back = min(limit, step + 1) }
                Text(range(start: max(start, first), end: end, step: step)).font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                    .frame(minWidth: 96)
                stepButton("chevron.right", disabled: step <= 0) { back = max(0, step - 1) }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var unit: TimeInterval { span == .day ? 3600 : 86400 }

    @ViewBuilder
    private func chart(drawn: [Point], shown: [Point], start: Date, end: Date, top: Double, today: Date) -> some View {
        Chart {
            ForEach(drawn) { p in
                AreaMark(x: .value("时间", p.center), y: .value("$", min(p.cost, top)))
                    .foregroundStyle(Palette.link.opacity(0.08))
                LineMark(x: .value("时间", p.center), y: .value("$", min(p.cost, top)))
                    .foregroundStyle(Palette.link).lineStyle(StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                // Past the top: held at the top edge as a hollow ring; the real figure shows on hover.
                if p.cost > top {
                    PointMark(x: .value("时间", p.center), y: .value("$", top))
                        .symbol {
                            Circle().strokeBorder(Palette.link, lineWidth: 1.4).background(Circle().fill(Palette.back))
                                .frame(width: 7, height: 7)
                        }
                } else {
                    PointMark(x: .value("时间", p.center), y: .value("$", p.cost))
                        .foregroundStyle(Palette.link).symbolSize(14)
                }
            }
        }
        .chartXScale(domain: start...end)
        .chartYScale(domain: 0...top)
        // Cut at the sides (points past the edges while sliding), not at the top, where a ring sits on the edge.
        .chartPlotStyle { $0.clipShape(SideClip()) }
        .chartXAxis {
            AxisMarks(values: ticks(start: start, end: end, today: today)) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.05))
                AxisValueLabel(centered: false) {
                    if let date = value.as(Date.self) { Text(tickLabel(date, today: today)) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: [0, top / 2, top]) { value in
                AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                AxisValueLabel { Text((value.as(Double.self) ?? 0).formatted(.number.precision(.fractionLength(0...1)))) }
            }
        }
        // The pointer's line, dot and label are their own view: hovering redraws them, not the chart.
        .chartOverlay { proxy in
            GeometryReader { geo in
                PoolHover(proxy: proxy, plot: proxy.plotFrame.map { geo[$0] } ?? CGRect(origin: .zero, size: geo.size),
                          width: geo.size.width, shown: shown, top: top, title: hoverTitle)
            }
        }
        .font(.system(size: 10)).monospacedDigit()
        .frame(height: 150)
        .animation(.easeOut(duration: 0.3), value: start)
    }

    private func stepButton(_ symbol: String, disabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                .frame(width: 30, height: 20)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.primary.opacity(0.7))
        .disabled(disabled)
    }

    /// Every hour (日) or day (周 / 月) from the first day with use, empty ones as 0. The hour still running is left
    /// out of the hours; today, still running, is in the days.
    private func points(today: Date, first: Date, now: Date) -> [Point] {
        if span == .day {
            let hourNow = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            var out: [Point] = []
            var t = first
            while t < hourNow {
                out.append(Point(start: t, center: t.addingTimeInterval(1800), cost: hourly[t] ?? 0))
                t = t.addingTimeInterval(3600)
            }
            return out
        }
        var days: [Date: Double] = [:]
        for (hour, cost) in hourly { days[calendar.startOfDay(for: hour), default: 0] += cost }
        var out: [Point] = []
        var d = first
        while d <= today {
            let next = calendar.date(byAdding: .day, value: 1, to: d)!
            out.append(Point(start: d, center: d.addingTimeInterval(next.timeIntervalSince(d) / 2), cost: days[d] ?? 0))
            d = next
        }
        return out
    }

    /// The three numbers over the chart, for the window shown.
    private func figures(_ shown: [Point], step: Int, today: Date, now: Date) -> [(Double?, String)] {
        let sum = shown.reduce(0) { $0 + $1.cost }, top = shown.map(\.cost).max()
        if span == .day {
            guard step == 0 else { return [(sum / 24, "小时均"), (top, "当日最高"), (sum, "当日合计")] }
            let hourNow = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            let last = hourly[hourNow.addingTimeInterval(-3600)].flatMap { $0 > 0 ? $0 : nil }
            let running = hourly[hourNow] ?? 0
            return [(last, "上一小时"), (top, "今日最高"), (sum + running, "今日合计")]
        }
        let name = "\(span.days) 天"
        guard step == 0 else { return [(shown.isEmpty ? nil : sum / Double(shown.count), "日均"), (top, name + "最高"), (sum, name + "合计")] }
        let yesterday = shown.count > 1 ? shown[shown.count - 2].cost : nil
        return [(yesterday, "昨天"), (top, name + "最高"), (sum, name + "合计")]
    }

    private func range(start: Date, end: Date, step: Int) -> String {
        let lastDay = calendar.date(byAdding: .day, value: -1, to: end)!
        if span == .day { return step == 0 ? "今天" : PoolText.day(start) }
        return "\(PoolText.day(start)) – \(step == 0 ? "今天" : PoolText.day(lastDay))"
    }

    private func ticks(start: Date, end: Date, today: Date) -> [Date] {
        if span == .day { return (0...6).map { start.addingTimeInterval(Double($0) * 4 * 3600) } }
        let every = span == .week ? 1 : 5
        var out: [Date] = []
        var d = calendar.date(byAdding: .day, value: -1, to: end)!
        var i = calendar.dateComponents([.day], from: d, to: today).day ?? 0
        while d >= start {
            if i % every == 0 { out.append(d.addingTimeInterval(12 * 3600)) }
            d = calendar.date(byAdding: .day, value: -1, to: d)!
            i += 1
        }
        return out
    }

    private func tickLabel(_ date: Date, today: Date) -> String {
        if span == .day { return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        return calendar.isDate(date, inSameDayAs: today) ? "今天" : PoolText.day(date)
    }

    private func hoverTitle(_ p: Point) -> String {
        guard span == .day else { return PoolText.day(p.start) }
        let f: (Date) -> String = { $0.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)) }
        return "\(f(p.start))–\(f(p.start.addingTimeInterval(3600)))"
    }

    /// The top of the scale for every page of a span. 日: the 99th-percentile hour that had any use, so one freak hour
    /// doesn't flatten every day; 周 / 月: the dearest day. Both rounded up.
    static func scaleTop(_ all: [Point], hourly: Bool) -> Double {
        guard hourly else { return niceTop(all.map(\.cost).max() ?? 0) }
        let busy = all.map(\.cost).filter { $0 > 0 }.sorted()
        guard !busy.isEmpty else { return niceTop(0) }
        return niceTop(busy[Int((Double(busy.count - 1) * 0.99).rounded())])
    }

    static func niceTop(_ value: Double) -> Double {
        let step: Double = value > 100 ? 50 : value > 40 ? 20 : value > 20 ? 10 : value > 5 ? 5 : 1
        return max(step, (value / step).rounded(.up) * step)
    }
}

/// The plot's frame, but open 8 points above and below.
private struct SideClip: Shape {
    func path(in rect: CGRect) -> Path { Path(rect.insetBy(dx: 0, dy: -8)) }
}

/// Over the chart, the hour or day under the pointer: a dashed line, a dot, and above the plot what it cost.
///
/// It keeps its own state, so following the pointer redraws only this, never the chart. And it wakes only when the
/// pointer moves: a page scrolled under a still pointer leaves it be. Redrawing the chart as it slid under the
/// pointer held up the page's scrolling for a second or so, and the trackpad lost the rest of the swipe.
private struct PoolHover: View {
    let proxy: ChartProxy
    let plot: CGRect
    let width: CGFloat
    let shown: [PoolChart.Point]
    let top: Double
    let title: (PoolChart.Point) -> String
    @State private var hovered: Date?
    /// Where on screen the pointer was at the last hover event, to tell a move from a scroll.
    @State private var pointer = Pointer()

    final class Pointer { var at: CGPoint? }

    var body: some View {
        let hover = hovered.flatMap { h in shown.min { abs($0.center.timeIntervalSince(h)) < abs($1.center.timeIntervalSince(h)) } }
        let mark = hover.flatMap { h in
            proxy.position(forX: h.center).flatMap { x in
                proxy.position(forY: min(h.cost, top)).map { (point: h, x: plot.minX + x, y: plot.minY + $0) }
            }
        }
        // Overlays, so the label sticking out above the plot does not move the line and the dot.
        Rectangle().fill(.clear).contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let screen = NSEvent.mouseLocation
                    defer { pointer.at = screen }
                    guard hovered != nil || (pointer.at.map { $0 != screen } ?? false) else { return }
                    let date = proxy.value(atX: location.x - plot.minX, as: Date.self)
                    if date != hovered { hovered = date }
                case .ended:
                    pointer.at = nil
                    if hovered != nil { hovered = nil }
                }
            }
            .overlay {
                if let mark {
                    ZStack {
                        Path { p in
                            p.move(to: CGPoint(x: mark.x, y: plot.minY))
                            p.addLine(to: CGPoint(x: mark.x, y: plot.maxY))
                        }
                        .stroke(Color.primary.opacity(0.3), style: StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
                        Circle().fill(Palette.link).frame(width: 7, height: 7).position(x: mark.x, y: mark.y)
                    }
                    .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .topLeading) {
                if let mark {
                    label(mark.point)
                        .fixedSize()
                        .alignmentGuide(.leading) { d in -min(max(0, mark.x - d.width / 2), width - d.width) }
                        .alignmentGuide(.top) { d in d.height + 2 - plot.minY }
                        .allowsHitTesting(false)
                }
            }
    }

    private func label(_ hover: PoolChart.Point) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title(hover)).font(.system(size: 10)).foregroundStyle(.secondary)
            Text(Fmt.usd(hover.cost)).font(.system(size: 11.5, weight: .semibold))
        }
        .monospacedDigit()
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(Palette.back, in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.primary.opacity(0.1)))
    }
}
