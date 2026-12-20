import SwiftUI
import Charts

/// 用量 on an account's page, under its two windows, from the readings UsageHistory keeps: how much this account's
/// 5-hour and 7-day windows hold, and the last 7 days as a chart.
struct UsageOverview: View {
    /// This account's readings, oldest first.
    let records: [UsageHistory.Record]
    /// To the minute: a fresh `Date()` each time would make every redraw of the page a new view here.
    var now = UsageCycle.thisMinute

    var body: some View {
        let weeks = UsageCycle.cycles(records, \.sevenDay, now: now)
        let weekFull = UsageEstimate(weeks), fiveFull = UsageEstimate(UsageCycle.cycles(records, \.fiveHour, now: now))
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "用量") {
                if let first = records.first { Text("自 \(SiteText.day(first.time)) 记录").monospacedDigit() }
            }
            SiteSheet {
                if records.isEmpty {
                    Text("还没有记录：开着切号时每次刷新都会记下").font(.system(size: 12)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 12)
                } else {
                    HStack(spacing: 0) {
                        EstimateFigure(title: "5 小时额度", estimate: fiveFull)
                        Rectangle().fill(Color.primary.opacity(0.07)).frame(width: 1).padding(.vertical, 4)
                        EstimateFigure(title: "7 天额度", estimate: weekFull).padding(.leading, 16)
                    }
                    .padding(14)
                    Hairline()
                    UsageChart(weeks: weeks, scale: weekFull.value ?? Self.roundUp(weeks.map(\.cost).max() ?? 1), now: now)
                        .padding(.horizontal, 14).padding(.top, 12).padding(.bottom, 10)
                }
            }
        }
    }

    static func roundUp(_ value: Double) -> Double {
        let step: Double = value > 200 ? 50 : value > 40 ? 20 : value > 10 ? 5 : 1
        return max(step, (value / step).rounded(.up) * step)
    }
}

/// 用量明细: each 7-day window, newest first, how much of it was used, and under it each of its 5-hour windows.
/// Only the newest is open at first.
struct UsageDetails: View {
    let records: [UsageHistory.Record]
    /// To the minute: a fresh `Date()` each time would make every redraw of the page a new view here.
    var now = UsageCycle.thisMinute

    var body: some View {
        let weeks = UsageCycle.cycles(records, \.sevenDay, now: now)
        let fives = UsageCycle.cycles(records, \.fiveHour, now: now)
        if !weeks.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                SiteLabel(title: "用量明细", note: "\(weeks.count) 个 7 天周期")
                SiteSheet {
                    ForEach(Array(weeks.reversed().enumerated()), id: \.element.id) { index, week in
                        if index > 0 { Hairline() }
                        WeekBlock(week: week, fives: fives.filter { week.holds($0) }.reversed(), openAtFirst: index == 0)
                    }
                }
            }
        }
    }
}

/// One window as the readings saw it: when it ran, how much of it was used and what that cost by its last reading.
struct UsageCycle: Identifiable {
    struct Reading { var time: Date; var pct: Double; var cost: Double }
    var start: Date
    var end: Date
    var readings: [Reading]
    var id: Date { end }
    var pct: Double { readings.last?.pct ?? 0 }
    var cost: Double { readings.last?.cost ?? 0 }
    func current(_ now: Date) -> Bool { end > now }

    /// Now, cut to the start of the minute.
    static var thisMinute: Date { Date(timeIntervalSince1970: (Date().timeIntervalSince1970 / 60).rounded(.down) * 60) }
    /// A 5-hour window that started inside this 7-day one.
    func holds(_ other: UsageCycle) -> Bool { other.start >= start.addingTimeInterval(-60) && other.start < end }

    /// The windows in the readings, oldest first. sub2api works each reset out afresh, so it moves by a second or
    /// two between readings; a reset more than ten minutes from the one before starts a new window. For a few minutes
    /// after a window ends sub2api still gives its reset, but with the percent back at 0 and the cost running down,
    /// so a reading taken once its window is over is not kept.
    static func cycles(_ records: [UsageHistory.Record], _ window: KeyPath<UsageHistory.Record, UsageHistory.Window?>, now: Date) -> [UsageCycle] {
        let length: TimeInterval = window == \UsageHistory.Record.fiveHour ? 5 * 3600 : 7 * 86400
        var out: [UsageCycle] = []
        for record in records {
            guard let w = record[keyPath: window], let reset = w.reset, record.time < reset else { continue }
            let reading = Reading(time: record.time, pct: w.pct, cost: w.cost)
            if let last = out.last, abs(last.end.timeIntervalSince(reset)) < 600 {
                out[out.count - 1].readings.append(reading)
            } else if w.pct > 0 || w.cost > 0 {
                out.append(UsageCycle(start: reset.addingTimeInterval(-length), end: reset, readings: [reading]))
            }
        }
        return out
    }
}

/// How much a full window holds: what each window cost over how much of it was used, the middle of those, from the
/// windows used to 10% or more (sub2api gives whole percents, so a smaller one says too little).
struct UsageEstimate {
    var value: Double?
    var low = 0.0, high = 0.0, count = 0

    init(_ cycles: [UsageCycle]) {
        let samples = cycles.filter { $0.pct >= 10 && $0.cost > 0 }.map { $0.cost / $0.pct * 100 }.sorted()
        guard !samples.isEmpty else { return }
        value = samples.count % 2 == 1 ? samples[samples.count / 2] : (samples[samples.count / 2 - 1] + samples[samples.count / 2]) / 2
        low = samples.first!; high = samples.last!; count = samples.count
    }
}

/// 5 小时额度 / 约 $10 / $9.4 – $10.8 · 12 个周期
private struct EstimateFigure: View {
    let title: String
    let estimate: UsageEstimate

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: 11)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 3) {
                if let value = estimate.value {
                    Text("约").font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary)
                    Text(Self.money(value, 0)).font(.system(size: 22, weight: .semibold)).tracking(-0.4)
                } else {
                    Text("—").font(.system(size: 22, weight: .semibold)).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 4)
            Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).padding(.top, 3)
        }
        .monospacedDigit().lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detail: String {
        guard estimate.value != nil else { return "暂无数据" }
        if estimate.count == 1 { return "按 1 个周期算" }
        return "\(Self.money(estimate.low, 1)) – \(Self.money(estimate.high, 1)) · \(estimate.count) 个周期"
    }

    private static func money(_ value: Double, _ digits: Int) -> String {
        "$" + value.formatted(.number.precision(.fractionLength(digits)))
    }
}

/// The last 7 days: 7-day used % (left axis) and what the window cost (right axis, scaled so the top is `scale`
/// dollars), broken where the window reset, with a dashed rule there.
private struct UsageChart: View {
    let weeks: [UsageCycle]
    let scale: Double
    let now: Date

    private struct Point: Identifiable { var id: Int; var time: Date; var pct: Double; var cost: Double; var window: Int }

    var body: some View {
        let from = now.addingTimeInterval(-7 * 86400)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                swatch(Palette.ink, "7 天已用 %")
                swatch(Palette.link, "窗口花费 $")
                Spacer()
            }
            .font(.system(size: 10.5)).foregroundStyle(.secondary)
            Chart {
                ForEach(weeks.filter { !$0.current(now) && $0.end > from }) { week in
                    RuleMark(x: .value("重置", week.end))
                        .foregroundStyle(Color.primary.opacity(0.25))
                        .lineStyle(StrokeStyle(lineWidth: 0.8, dash: [3, 3]))
                        .annotation(position: .top, alignment: .leading, spacing: 2) {
                            Text("重置").font(.system(size: 9.5)).foregroundStyle(.tertiary)
                        }
                }
                ForEach(points) { p in
                    LineMark(x: .value("时间", p.time), y: .value("%", p.pct), series: .value("段", "pct\(p.window)"))
                        .foregroundStyle(Palette.ink).lineStyle(StrokeStyle(lineWidth: 1.6)).interpolationMethod(.stepEnd)
                }
                ForEach(points) { p in
                    LineMark(x: .value("时间", p.time), y: .value("%", min(100, p.cost / scale * 100)), series: .value("段", "cost\(p.window)"))
                        .foregroundStyle(Palette.link).lineStyle(StrokeStyle(lineWidth: 1.4)).interpolationMethod(.stepEnd)
                }
            }
            .chartXScale(domain: from...now)
            .chartPlotStyle { $0.clipped() }
            .chartYScale(domain: 0...100)
            .chartXAxis {
                AxisMarks(values: .stride(by: .day)) { _ in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                    AxisValueLabel(format: .dateTime.month(.defaultDigits).day(), centered: false)
                }
            }
            .chartYAxis {
                AxisMarks(position: .leading, values: [0, 25, 50, 75, 100]) { value in
                    AxisGridLine().foregroundStyle(Color.primary.opacity(0.06))
                    AxisValueLabel { Text("\(value.as(Int.self) ?? 0)%") }
                }
                AxisMarks(position: .trailing, values: [0, 25, 50, 75, 100]) { value in
                    AxisValueLabel {
                        Text("$" + (Double(value.as(Int.self) ?? 0) / 100 * scale).formatted(.number.precision(.fractionLength(0))))
                            .foregroundStyle(Palette.link)
                    }
                }
            }
            .font(.system(size: 10)).monospacedDigit()
            .frame(height: 168)
        }
    }

    private func swatch(_ color: Color, _ title: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 1).fill(color).frame(width: 12, height: 2)
            Text(title)
        }
    }

    /// Each window's readings, the last carried on to where it ended (or to now): a reading the same as the one
    /// before is not kept.
    private var points: [Point] {
        var out: [Point] = []
        for (index, week) in weeks.enumerated() where week.end > now.addingTimeInterval(-7 * 86400) {
            for r in week.readings { out.append(Point(id: out.count, time: r.time, pct: r.pct, cost: r.cost, window: index)) }
            if let last = week.readings.last, min(week.end, now) > last.time {
                out.append(Point(id: out.count, time: min(week.end, now), pct: last.pct, cost: last.cost, window: index))
            }
        }
        return out
    }
}

/// A 7-day window: its dates, how much was used and what that cost, and under it, folded or not, each 5-hour window.
private struct WeekBlock: View {
    let week: UsageCycle
    let fives: [UsageCycle]
    @State private var toggled = false
    private let openAtFirst: Bool

    init(week: UsageCycle, fives: [UsageCycle], openAtFirst: Bool) {
        self.week = week; self.fives = fives; self.openAtFirst = openAtFirst
    }

    var body: some View {
        let open = openAtFirst != toggled
        VStack(spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.22)) { toggled.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)).foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 10)
                    Text("7 天 · \(Self.day(week.start)) – \(Self.day(week.end))").fontWeight(.semibold)
                    if week.current(Date()) { Text("进行中").foregroundStyle(.secondary) }
                    Spacer(minLength: 8)
                    UsageBar(pct: week.pct).frame(width: 90)
                    Text("\(Int(week.pct.rounded()))%").foregroundStyle(QuotaLine.tint(week.pct)).frame(width: 38, alignment: .trailing)
                    Text(Fmt.usd(week.cost)).frame(width: 64, alignment: .trailing)
                }
                .font(.system(size: 12)).monospacedDigit()
                .padding(.horizontal, 14).padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                ForEach(fives) { five in
                    Hairline().padding(.leading, 34)
                    HStack(spacing: 10) {
                        Text("5 小时 · \(Self.moment(five.start)) – \(five.end.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits)))")
                            .foregroundStyle(.secondary)
                        if five.current(Date()) { Text("进行中").foregroundStyle(.tertiary) }
                        Spacer(minLength: 8)
                        UsageBar(pct: five.pct).frame(width: 90)
                        Text("\(Int(five.pct.rounded()))%").foregroundStyle(QuotaLine.tint(five.pct)).frame(width: 38, alignment: .trailing)
                        Text(Fmt.usd(five.cost)).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    }
                    .font(.system(size: 11.5)).monospacedDigit()
                    .padding(.leading, 34).padding(.trailing, 14).padding(.vertical, 7)
                }
                if fives.isEmpty {
                    Hairline().padding(.leading, 34)
                    Text("这段时间没有 5 小时窗口的记录").font(.system(size: 11.5)).foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 34).padding(.vertical, 7)
                }
            }
        }
    }

    private static func day(_ date: Date) -> String {
        date.formatted(.dateTime.month(.defaultDigits).day())
    }
    private static func moment(_ date: Date) -> String {
        date.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
}

/// How much of a window was used, as a thin bar.
private struct UsageBar: View {
    let pct: Double

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(QuotaLine.tint(pct).opacity(0.8)).frame(width: geo.size.width * max(0, min(100, pct)) / 100)
            }
        }
        .frame(height: 5)
    }
}
