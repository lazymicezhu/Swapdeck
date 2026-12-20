import SwiftUI

/// Ciallo's swimlanes, on 概览 and an account's page: one lane per account on a shared time axis, a mark for every
/// Ciallo check (ink for 正常, red for 异常), a faint band while the last verdict holds, and fingerprints on a
/// thinner track underneath. Checks and fingerprints that failed are left out. Tap a mark to read it; tap a lane's
/// name to open the account; drag sideways to go back in time.
struct CheckLanes: View {
    let accounts: [SiteAccount]
    /// Tapping a lane's name opens that account (概览 only).
    var opens = true
    /// Where the right edge rests, for an account whose records stopped (已移除): its last record rather than now.
    var until: Date? = nil
    @State private var hover: LaneHover?
    @State private var scroll = LaneScroll()
    /// Which five lanes are shown, so the legend and the line a mark is read on stay in sight however many accounts there are.
    @State private var page = 0
    private var checks = CheckStore.shared

    init(accounts: [SiteAccount], opens: Bool = true, until: Date? = nil) { self.accounts = accounts; self.opens = opens; self.until = until }

    // Nothing here reads how far the lanes are scrolled: sliding them redraws the axis and the rows, not this.
    var body: some View {
        let lanes = accounts.map { account in
            Lane(account: account,
                 checks: checks.records(for: account.name).filter { $0.date != nil && $0.verdict != .failed && $0.verdict != .quota }
                    .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) },
                 prints: checks.prints(for: account.name).filter { $0.date != nil && $0.error == nil && $0.prediction != nil })
        }
        let oldest = lanes.compactMap { $0.checks.first?.date }.min()
        let pages = max(1, (lanes.count + LanePager.size - 1) / LanePager.size), page = min(self.page, pages - 1)
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "检测记录") {
                if pages > 1 {
                    LanePager(page: page, pages: pages, count: lanes.count) { self.page = $0; hover = nil }.padding(.trailing, 8)
                }
                // Choosing a span, the one in use included, comes back to now (or the last record).
                SiteChoice(options: LaneSpan.allCases.map { ($0, $0.title) },
                           selection: Binding(get: { scroll.span }, set: { scroll.span = $0; scroll.back = scroll.home }))
            }
            SiteSheet {
                LaneAxis(scroll: scroll).frame(height: 26)
                ForEach(lanes[min(lanes.count, page * LanePager.size)..<min(lanes.count, (page + 1) * LanePager.size)]) { lane in
                    Hairline()
                    // One height whatever part of the time axis is in view.
                    LaneRow(lane: lane, scroll: scroll, hover: $hover, open: opens ? { SiteNav.shared.open(lane.id) } : nil)
                        .frame(height: lane.prints.isEmpty ? 40 : 48)
                }
                Hairline()
                Group {
                    if let hover {
                        Text(hover.text).foregroundStyle(hover.tint ?? Color.primary).lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                            .onTapGesture { self.hover = nil }
                    } else {
                        LaneLegend()
                    }
                }
                .font(.site(11)).monospacedDigit()
                .frame(maxWidth: .infinity, minHeight: 16, alignment: .leading)
                .padding(.horizontal, 14).padding(.vertical, 9)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { scroll.width = max(1, $0 - Lane.header - 16) }
            // A sideways drag moves along the time axis; an upright one is left to the page.
            .simultaneousGesture(DragGesture(minimumDistance: 8)
                .onChanged { scroll.drag($0.translation) }
                .onEnded { _ in scroll.release() })
        }
        .onChange(of: oldest, initial: true) { scroll.oldest = oldest }
        .onChange(of: until, initial: true) { scroll.until = until; scroll.back = scroll.home }
    }
}

/// ‹ 1–5 / 11 ›: five lanes at a time.
private struct LanePager: View {
    static let size = 5
    let page: Int
    let pages: Int
    let count: Int
    let go: (Int) -> Void

    var body: some View {
        HStack(spacing: 2) {
            step("chevron.left", to: page - 1)
            Text("\(page * Self.size + 1)–\(min(count, (page + 1) * Self.size)) / \(count)").monospacedDigit()
                .frame(minWidth: 56)
            step("chevron.right", to: page + 1)
        }
    }

    private func step(_ symbol: String, to target: Int) -> some View {
        let disabled = target < 0 || target >= pages
        return Button { go(target) } label: {
            Image(systemName: symbol).font(.site(10, .semibold))
                .frame(width: 22, height: 18)
                .padding(.vertical, 8).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, -8)
        .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.primary.opacity(0.7))
        .disabled(disabled)
    }
}

/// The span the lanes show and how far back from now their right edge is, moved by a sideways drag.
@Observable @MainActor
final class LaneScroll {
    var span: LaneSpan = .day
    var back: TimeInterval = 0
    @ObservationIgnored var width: CGFloat = 300
    @ObservationIgnored var oldest: Date?
    /// The last record of an account that has stopped: the right edge comes back to just after it instead of now.
    @ObservationIgnored var until: Date?
    @ObservationIgnored private var grabbed: TimeInterval?
    /// A drag goes one way from its first move to its end: along the lanes, or down the page.
    @ObservationIgnored private var sideways: Bool?

    var end: Date { Date().addingTimeInterval(-back) }

    /// How far back the right edge rests: now, or a little past the last record.
    var home: TimeInterval {
        guard let until else { return 0 }
        return max(0, Date().timeIntervalSince(until) - span.seconds * 0.05)
    }

    /// Pulling the lanes to the right shows what came before, as far as the oldest check at mid-axis.
    private func move(to value: TimeInterval) {
        let limit = max(home, Date().timeIntervalSince(oldest ?? Date()) - span.seconds / 2)
        let next = max(0, min(limit, value))
        if next != back { back = next }
    }

    func drag(_ translation: CGSize) {
        if sideways == nil { sideways = abs(translation.width) > abs(translation.height) }
        guard sideways == true else { return }
        if grabbed == nil { grabbed = back }
        move(to: (grabbed ?? 0) + Double(translation.width / width) * span.seconds)
    }

    func release() { grabbed = nil; sideways = nil }
}

/// The hours or days along the top.
private struct LaneAxis: View {
    let scroll: LaneScroll

    var body: some View {
        let end = scroll.end, start = end.addingTimeInterval(-scroll.span.seconds)
        let ticks = LaneTick.ticks(start: start, end: end, span: scroll.span)
        HStack(spacing: 0) {
            Color.clear.frame(width: Lane.header)
            Canvas { context, size in
                for tick in ticks {
                    let x = LaneTrack.x(tick.date, start: start, end: end, width: size.width)
                    guard x >= 16, x <= size.width - 16 else { continue }
                    context.draw(Text(tick.label).font(.site(10, tick.major ? .semibold : .regular).monospacedDigit())
                        .foregroundStyle(tick.major ? Color.primary.opacity(0.7) : Color.secondary), at: CGPoint(x: x, y: 13))
                }
            }
        }
    }
}

/// One account's name and track, at wherever the lanes are scrolled to.
private struct LaneRow: View {
    let lane: Lane
    let scroll: LaneScroll
    @Binding var hover: LaneHover?
    let open: (() -> Void)?

    var body: some View {
        let end = scroll.end, start = end.addingTimeInterval(-scroll.span.seconds)
        HStack(spacing: 0) {
            LaneHeader(lane: lane, start: start, end: end)
                .frame(width: Lane.header, alignment: .leading).frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture { open?() }
            LaneTrack(lane: lane, start: start, end: end, ticks: LaneTick.ticks(start: start, end: end, span: scroll.span), hover: $hover)
        }
    }
}

enum LaneSpan: CaseIterable {
    case day, week, month
    var seconds: TimeInterval { self == .day ? 86400 : self == .week ? 7 * 86400 : 30 * 86400 }
    var title: String { self == .day ? "24 小时" : self == .week ? "7 天" : "30 天" }
}

struct Lane: Identifiable {
    /// Narrower than the Mac app's 132: the phone gives the track the room.
    static let header: CGFloat = 100
    let id: String
    let label: String
    let mail: String
    let checks: [CheckRecord]
    let prints: [FingerprintRecord]

    init(account: SiteAccount, checks: [CheckRecord], prints: [FingerprintRecord]) {
        id = account.name; label = account.label; mail = account.mail; self.checks = checks; self.prints = prints
    }
}

/// The mark last tapped: which one, what it says, and where it sits, for the guide drawn through it.
struct LaneHover: Equatable {
    let key: String
    let text: String
    let tint: Color?
    let lane: String
    let date: Date
}

struct LaneTick {
    let date: Date
    let label: String
    let major: Bool

    /// Every 6 hours, or every day for 7 天 and every 7th for 30 天: half as many as the Mac app's wider axis.
    static func ticks(start: Date, end: Date, span: LaneSpan) -> [LaneTick] {
        let calendar = Calendar.current
        var out: [LaneTick] = []
        if span == .day {
            var hour = calendar.dateInterval(of: .hour, for: start)?.start ?? start
            while hour <= end {
                let h = calendar.component(.hour, from: hour)
                if hour >= start, h % 6 == 0 {
                    out.append(LaneTick(date: hour, label: h == 0 ? SiteText.day(hour) : String(format: "%02d:00", h), major: h == 0))
                }
                hour = hour.addingTimeInterval(3600)
            }
        } else {
            let stride = span == .week ? 1 : 7
            var day = calendar.startOfDay(for: start), index = 0
            while day <= end {
                if day >= start, index % stride == 0 { out.append(LaneTick(date: day, label: SiteText.day(day), major: true)) }
                day = calendar.date(byAdding: .day, value: 1, to: day) ?? day.addingTimeInterval(86400)
                index += 1
            }
        }
        return out
    }
}

private struct LaneHeader: View {
    let lane: Lane
    let start: Date
    let end: Date

    var body: some View {
        let shown = lane.checks.filter { ($0.date ?? .distantPast) >= start && ($0.date ?? .distantPast) <= end }
        let good = shown.filter { $0.verdict == .normal }.count, bad = shown.filter { $0.verdict == .abnormal }.count
        VStack(alignment: .leading, spacing: 2) {
            let label = Text(lane.label).font(.site(12, .semibold)).lineLimit(1)
            // The mailbox name is shown whole or not at all: squeezed, it is a stray letter.
            ViewThatFits(in: .horizontal) {
                if !lane.mail.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        label
                        Text(lane.mail).font(.site(10.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .fixedSize()
                }
                label.truncationMode(.middle)
            }
            Group {
                if shown.isEmpty {
                    Text("没有检测").foregroundStyle(.tertiary)
                } else {
                    Text(good > 0 || bad == 0 ? "正常 \(good)" : "").foregroundStyle(.secondary)
                        + Text(good > 0 && bad > 0 ? " · " : "").foregroundStyle(.secondary)
                        + Text(bad > 0 ? "异常 \(bad)" : "").foregroundStyle(Palette.alarm)
                }
            }
            .font(.site(10.5)).monospacedDigit().lineLimit(1)
        }
        .padding(.leading, 14).padding(.trailing, 8)
    }
}

private struct LaneTrack: View {
    let lane: Lane
    let start: Date
    let end: Date
    let ticks: [LaneTick]
    @Binding var hover: LaneHover?

    /// A verdict holds until the next check, but not for more than this — unless a normal check follows a normal one,
    /// then the band runs through the gap so the two join.
    private static let hold: TimeInterval = 12 * 3600
    private static let inset: CGFloat = 8
    /// How far from a mark a finger may land and still pick it.
    private static let reach: CGFloat = 14

    static func x(_ date: Date, start: Date, end: Date, width: CGFloat) -> CGFloat {
        inset + CGFloat(date.timeIntervalSince(start) / max(1, end.timeIntervalSince(start))) * max(1, width - inset * 2)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width, height = geo.size.height
            let main = lane.prints.isEmpty ? height / 2 : height * 0.38
            let low = height * 0.78
            Canvas { context, size in
                for tick in ticks {
                    let x = Self.x(tick.date, start: start, end: end, width: width)
                    context.stroke(Path { $0.move(to: CGPoint(x: x, y: 0)); $0.addLine(to: CGPoint(x: x, y: size.height)) },
                                   with: .color(Color.primary.opacity(tick.major ? 0.07 : 0.035)), lineWidth: tick.major ? 1 : 0.5)
                }
                context.stroke(Path { $0.move(to: CGPoint(x: 0, y: main)); $0.addLine(to: CGPoint(x: size.width, y: main)) },
                               with: .color(Color.primary.opacity(0.05)), lineWidth: 1)
                let dated = lane.checks.compactMap { record in record.date.map { (record, $0) } }
                // Bands: from a judged check to the next one, as long as the verdict could still hold.
                for (index, (record, from)) in dated.enumerated() where record.verdict == .normal || record.verdict == .abnormal {
                    let following = index + 1 < dated.count ? dated[index + 1] : nil
                    let joins = record.verdict == .normal && following?.0.verdict == .normal
                    let until = following.map { joins ? $0.1 : min($0.1, from.addingTimeInterval(Self.hold)) } ?? min(Date(), from.addingTimeInterval(Self.hold))
                    guard until > start, from < end, until > from else { continue }
                    let x0 = max(4, Self.x(max(from, start), start: start, end: end, width: width))
                    let x1 = min(width - 4, Self.x(until, start: start, end: end, width: width))
                    guard x1 - x0 >= 1 else { continue }
                    context.fill(Path(roundedRect: CGRect(x: x0, y: main - 7, width: x1 - x0, height: 14), cornerRadius: 4),
                                 with: .color(record.verdict == .abnormal ? Palette.alarm.opacity(0.16) : Color.primary.opacity(0.07)))
                }
                for (record, date) in dated where date >= start && date <= end {
                    let x = Self.x(date, start: start, end: end, width: width)
                    let on = hover?.key == Self.key(record)
                    let w: CGFloat = on ? 5 : 3.5, h: CGFloat = on ? 18 : 13
                    let color = record.verdict == .normal ? Color.primary : record.verdict == .abnormal ? Palette.alarm : Color.secondary.opacity(0.6)
                    context.fill(Path(roundedRect: CGRect(x: x - w / 2, y: main - h / 2, width: w, height: h), cornerRadius: w / 2), with: .color(color))
                }
                for print in lane.prints {
                    guard let date = print.date, date >= start, date <= end else { continue }
                    let x = Self.x(date, start: start, end: end, width: width)
                    let r: CGFloat = hover?.key == Self.key(print) ? 5 : 3.8
                    if print.match == false {
                        context.fill(Path { p in
                            p.move(to: CGPoint(x: x, y: low - r)); p.addLine(to: CGPoint(x: x + r, y: low + r)); p.addLine(to: CGPoint(x: x - r, y: low + r)); p.closeSubpath()
                        }, with: .color(Palette.alarm))
                    } else {
                        context.fill(Path { p in
                            p.move(to: CGPoint(x: x, y: low - r)); p.addLine(to: CGPoint(x: x + r, y: low)); p.addLine(to: CGPoint(x: x, y: low + r))
                            p.addLine(to: CGPoint(x: x - r, y: low)); p.closeSubpath()
                        }, with: .color(Color.primary.opacity(0.55)))
                    }
                }
                if let hover, hover.lane == lane.id, hover.date >= start, hover.date <= end {
                    let guide = Self.x(hover.date, start: start, end: end, width: width)
                    context.stroke(Path { $0.move(to: CGPoint(x: guide, y: 0)); $0.addLine(to: CGPoint(x: guide, y: size.height)) },
                                   with: .color(Color.primary.opacity(0.15)), lineWidth: 0.8)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { point in
                let found = nearest(point, width: width, main: main, low: low)
                hover = found == nil || found?.key == hover?.key ? nil : found
            }
        }
    }

    private static func key(_ record: CheckRecord) -> String { "c" + record.id }
    private static func key(_ record: FingerprintRecord) -> String { "f" + record.id }

    /// The mark nearest the finger, if one is within reach of it: on the track the finger is nearer, else the other.
    private func nearest(_ point: CGPoint, width: CGFloat, main: CGFloat, low: CGFloat) -> LaneHover? {
        let lower = !lane.prints.isEmpty && abs(point.y - low) < abs(point.y - main)
        return lower ? (printMark(point, width) ?? checkMark(point, width)) : (checkMark(point, width) ?? printMark(point, width))
    }

    private func when(_ date: Date) -> String {
        date.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }

    private func printMark(_ point: CGPoint, _ width: CGFloat) -> LaneHover? {
        let best = lane.prints.compactMap { print in print.date.flatMap { $0 >= start && $0 <= end ? (print, abs(Self.x($0, start: start, end: end, width: width) - point.x)) : nil } }
            .filter { $0.1 <= Self.reach }.min { $0.1 < $1.1 }?.0
        guard let print = best, let date = print.date else { return nil }
        let name = lane.label
        if let error = print.error {
            return LaneHover(key: Self.key(print), text: "\(name) · \(when(date)) · 指纹失败：\(error)", tint: Palette.warn, lane: lane.id, date: date)
        }
        let verdict = print.match.map { $0 ? "一致" : "和请求的 \(print.model ?? "模型") 不一致" } ?? ""
        let text = [name, when(date), "指纹 \(print.prediction ?? "—")", print.probability.map(SiteText.percent), verdict]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return LaneHover(key: Self.key(print), text: text, tint: print.match == false ? Palette.alarm : nil, lane: lane.id, date: date)
    }

    private func checkMark(_ point: CGPoint, _ width: CGFloat) -> LaneHover? {
        let best = lane.checks.compactMap { record in record.date.flatMap { $0 >= start && $0 <= end ? (record, abs(Self.x($0, start: start, end: end, width: width) - point.x)) : nil } }
            .filter { $0.1 <= Self.reach }.min { $0.1 < $1.1 }?.0
        guard let record = best, let date = record.date else { return nil }
        let verdict: String, tint: Color?
        switch record.verdict {
        case .normal: (verdict, tint) = ("正常", nil)
        case .abnormal: (verdict, tint) = ("异常", Palette.alarm)
        case .unmarked: (verdict, tint) = ("待标记", nil)
        case .quota: (verdict, tint) = ("额度用尽", Palette.warn)
        case .failed: (verdict, tint) = ("失败" + (record.status.map { " \($0)" } ?? ""), Palette.warn)
        }
        let said = (record.ok ? record.reply : record.error)?.replacingOccurrences(of: "\n", with: " ")
        let text = [lane.label, when(date), "Ciallo \(verdict)", record.first_token.map { String(format: "首字 %.1fs", $0) }, said]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return LaneHover(key: Self.key(record), text: text, tint: tint, lane: lane.id, date: date)
    }
}

private struct LaneLegend: View {
    var body: some View {
        HStack(spacing: 12) {
            item(Capsule().fill(Color.primary).frame(width: 3.5, height: 11), "正常")
            item(Capsule().fill(Palette.alarm).frame(width: 3.5, height: 11), "异常")
            item(Capsule().fill(Color.secondary.opacity(0.6)).frame(width: 3.5, height: 11), "待标记")
            item(Rectangle().fill(Color.primary.opacity(0.55)).frame(width: 6, height: 6).rotationEffect(.degrees(45)), "指纹一致")
            item(Image(systemName: "triangle.fill").font(.system(size: 7)).foregroundStyle(Palette.alarm), "指纹不一致")
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .lineLimit(1).minimumScaleFactor(0.85)
    }

    private func item(_ mark: some View, _ text: String) -> some View {
        HStack(spacing: 5) { mark.frame(width: 8); Text(text) }
    }
}
