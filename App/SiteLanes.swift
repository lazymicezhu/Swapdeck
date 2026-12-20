import SwiftUI
import AppKit

/// Ciallo's swimlanes, in the 站点详情 window (and 用量's 降智检测, a lane a line): one lane per account on a shared time axis, a mark for every
/// Ciallo check (ink for 正常, red for 异常), a faint band while the last verdict holds, and fingerprints on a
/// thinner track underneath. Checks and fingerprints that failed are left out. Hover a mark to read it; click a lane to open it.
struct CheckLanes: View {
    let accounts: [SiteAccount]
    /// Lanes made elsewhere (用量's CLI checks, Ciallo and fingerprints) instead of the relay's accounts.
    private let given: [Lane]?
    /// Clicking a lane opens that account (概览 only).
    var opens = true
    /// Where the right edge rests, for an account whose records stopped (已移除): its last record rather than now.
    var until: Date? = nil
    /// The mark under the pointer, read only by the tracks and the line under them: moving over the lanes does not
    /// make them all again.
    @State private var hover = LaneHoverState()
    @State private var scroll = LaneScroll()
    /// Which five lanes are shown, so the legend and the line a mark is read on stay in sight however many accounts there are.
    @State private var page = 0
    private var checks = CheckStore.shared

    init(accounts: [SiteAccount], opens: Bool = true, until: Date? = nil) { self.accounts = accounts; self.given = nil; self.opens = opens; self.until = until }
    /// Lanes made by the caller, which opens nothing on a click.
    init(lanes: [Lane]) { self.accounts = []; self.given = lanes; self.opens = false }

    // Nothing here reads how far the lanes are scrolled: sliding them redraws the axis and the rows, not this.
    var body: some View {
        let lanes = given ?? accounts.map { account in
            Lane(account: account,
                 checks: checks.records(for: account.name).filter { $0.date != nil && $0.verdict != .failed && $0.verdict != .quota }
                    .sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) },
                 prints: checks.fingerprints(for: account.name).filter { $0.date != nil && $0.error == nil && $0.prediction != nil })
        }
        // The oldest record of either kind, on any lane: as far back as the lanes go.
        let oldest = lanes.compactMap { lane in [lane.checks.compactMap(\.date).min(), lane.prints.compactMap(\.date).min()].compactMap { $0 }.min() }.min()
        let pages = max(1, (lanes.count + LanePager.size - 1) / LanePager.size), page = min(self.page, pages - 1)
        VStack(alignment: .leading, spacing: 0) {
            SiteLabel(title: "检测记录") {
                if pages > 1 {
                    LanePager(page: page, pages: pages, count: lanes.count) { self.page = $0; hover.current = nil }.padding(.trailing, 6)
                }
                HStack(spacing: 12) {
                    ForEach(LaneSpan.allCases, id: \.self) { item in
                        // Choosing a span, the one in use included, comes back to now (or the last record).
                        Button(item.title) { scroll.span = item; scroll.back = scroll.home }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: scroll.span == item ? .semibold : .regular))
                            .foregroundStyle(scroll.span == item ? Color.primary : Color.secondary)
                            .contentShape(Rectangle())
                    }
                }
            }
            SiteSheet {
                LaneAxis(scroll: scroll).frame(height: 26)
                ForEach(lanes[min(lanes.count, page * LanePager.size)..<min(lanes.count, (page + 1) * LanePager.size)]) { lane in
                    Hairline()
                    // One height whatever part of the time axis is in view.
                    LaneRow(lane: lane, scroll: scroll, hover: hover)
                        .frame(height: lane.prints.isEmpty ? 40 : 48)
                        .contentShape(Rectangle())
                        .onTapGesture { if opens { SiteSelection.shared.account = lane.id } }
                }
                Hairline()
                LaneFooter(hover: hover)
            }
            // Two fingers sideways, or a drag, moves along the time axis.
            .onHover { scroll.inside = $0 }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { scroll.width = max(1, $0 - Lane.header - 16) }
            .gesture(DragGesture(minimumDistance: 5)
                .onChanged { scroll.drag($0.translation.width) }
                .onEnded { _ in scroll.grabbed = nil })
        }
        .onChange(of: oldest, initial: true) { scroll.oldest = oldest }
        .onChange(of: until, initial: true) { scroll.until = until; scroll.back = scroll.home }
        .onAppear { scroll.start() }
        .onDisappear { scroll.stop() }
    }
}

/// The mark under the pointer, shared by the tracks and the line under them.
@Observable @MainActor
final class LaneHoverState {
    var current: LaneHover?
}

/// Under the lanes: what the mark under the pointer is, or the legend.
private struct LaneFooter: View {
    let hover: LaneHoverState

    var body: some View {
        Group {
            if let hover = hover.current {
                Text(hover.text).foregroundStyle(hover.tint ?? Color.primary).lineLimit(1).truncationMode(.tail)
            } else {
                LaneLegend()
            }
        }
        .font(.system(size: 11)).monospacedDigit()
        .frame(maxWidth: .infinity, minHeight: 16, maxHeight: 16, alignment: .leading)
        .padding(.horizontal, 14).padding(.vertical, 9)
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
        HStack(spacing: 4) {
            step("chevron.left", to: page - 1)
            Text("\(page * Self.size + 1)–\(min(count, (page + 1) * Self.size)) / \(count)").monospacedDigit()
                .frame(minWidth: 56)
            step("chevron.right", to: page + 1)
        }
    }

    private func step(_ symbol: String, to target: Int) -> some View {
        let disabled = target < 0 || target >= pages
        return Button { go(target) } label: {
            Image(systemName: symbol).font(.system(size: 9, weight: .semibold))
                .frame(width: 18, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(disabled ? Color.secondary.opacity(0.4) : Color.primary.opacity(0.7))
        .disabled(disabled)
    }
}

/// The span the lanes show and how far back from now their right edge is, moved by a sideways scroll or a drag.
@Observable @MainActor
final class LaneScroll {
    var span: LaneSpan = .day
    var back: TimeInterval = 0
    @ObservationIgnored var inside = false
    @ObservationIgnored var width: CGFloat = 400
    @ObservationIgnored var oldest: Date?
    /// The last record of an account that has stopped: the right edge comes back to just after it instead of now.
    @ObservationIgnored var until: Date?
    @ObservationIgnored var grabbed: TimeInterval?
    @ObservationIgnored private var monitor: Any?
    /// A trackpad gesture goes one way from its first move to the end of its glide: along the lanes, or down the page.
    @ObservationIgnored private var sideways: Bool?

    /// What the lanes show, worked out once for the axis and every row rather than by each: held for a second at
    /// the same span and place, so they all draw the same stretch of time.
    var window: LaneWindow {
        let now = Date(), back = back, span = span
        if let cached, cached.back == back, cached.span == span, now.timeIntervalSince(cached.at) < 1 { return cached.window }
        let end = now.addingTimeInterval(-back), start = end.addingTimeInterval(-span.seconds)
        let window = LaneWindow(start: start, end: end, ticks: LaneTick.ticks(start: start, end: end, span: span))
        cached = (back, span, now, window)
        return window
    }
    @ObservationIgnored private var cached: (back: TimeInterval, span: LaneSpan, at: Date, window: LaneWindow)?

    /// How far back the right edge rests: now, or a little past the last record.
    var home: TimeInterval {
        guard let until else { return 0 }
        return max(0, Date().timeIntervalSince(until) - span.seconds * 0.05)
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY, precise = event.hasPreciseScrollingDeltas
            let phase = event.phase, glide = event.momentumPhase
            let used = MainActor.assumeIsolated { self?.wheel(dx, dy, precise, phase, glide) ?? false }
            return used ? nil : event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// Pulling the lanes to the right shows what came before, as far as the oldest check at mid-axis.
    private func move(to value: TimeInterval) {
        let limit = max(home, Date().timeIntervalSince(oldest ?? Date()) - span.seconds / 2)
        let next = max(0, min(limit, value))
        if next != back { back = next }
    }

    private func wheel(_ dx: CGFloat, _ dy: CGFloat, _ precise: Bool, _ phase: NSEvent.Phase, _ glide: NSEvent.Phase) -> Bool {
        if phase.isEmpty, glide.isEmpty {
            // A wheel: no gesture to follow, each notch on its own.
            guard inside, abs(dx) > abs(dy) else { return false }
            move(to: back + Double(dx * (precise ? 1 : 10) / width) * span.seconds)
            return true
        }
        if phase.contains(.began) || phase.contains(.mayBegin) { sideways = nil }
        if sideways == nil, phase.contains(.began) || phase.contains(.changed), dx != 0 || dy != 0 {
            sideways = inside && abs(dx) > abs(dy)
        }
        guard sideways == true else { return false }
        move(to: back + Double(dx / width) * span.seconds)
        return true
    }

    func drag(_ translation: CGFloat) {
        if grabbed == nil { grabbed = back }
        move(to: (grabbed ?? 0) + Double(translation / width) * span.seconds)
    }
}

/// The hours or days along the top.
private struct LaneAxis: View {
    let scroll: LaneScroll

    var body: some View {
        let window = scroll.window
        let start = window.start, end = window.end, ticks = window.ticks
        HStack(spacing: 0) {
            Color.clear.frame(width: Lane.header)
            Canvas { context, size in
                for tick in ticks {
                    let x = LaneTrack.x(tick.date, start: start, end: end, width: size.width)
                    guard x >= 14, x <= size.width - 14 else { continue }
                    context.draw(Text(tick.label).font(.system(size: 10, weight: tick.major ? .semibold : .regular).monospacedDigit())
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
    let hover: LaneHoverState

    var body: some View {
        let window = scroll.window
        HStack(spacing: 0) {
            LaneHeader(lane: lane, start: window.start, end: window.end).frame(width: Lane.header, alignment: .leading)
            LaneTrack(lane: lane, start: window.start, end: window.end, ticks: window.ticks, hover: hover)
        }
    }
}

enum LaneSpan: CaseIterable {
    case day, week, month
    var seconds: TimeInterval { self == .day ? 86400 : self == .week ? 7 * 86400 : 30 * 86400 }
    var title: String { self == .day ? "24 小时" : self == .week ? "7 天" : "30 天" }
}

struct Lane: Identifiable {
    static let header: CGFloat = 132
    let id: String
    let label: String
    let mail: String
    /// Under the pointer on the lane's name.
    let tip: String
    let checks: [CheckRecord]
    let prints: [FingerprintRecord]

    init(account: SiteAccount, checks: [CheckRecord], prints: [FingerprintRecord]) {
        self.init(id: account.name, label: account.label, mail: account.mail, tip: account.name, checks: checks, prints: prints)
    }

    init(id: String, label: String, mail: String = "", tip: String, checks: [CheckRecord] = [], prints: [FingerprintRecord]) {
        self.id = id; self.label = label; self.mail = mail; self.tip = tip; self.checks = checks; self.prints = prints
    }
}

struct LaneHover: Equatable {
    let key: String
    let text: String
    let tint: Color?
}

struct LaneWindow {
    let start: Date
    let end: Date
    let ticks: [LaneTick]
}

struct LaneTick {
    let date: Date
    let label: String
    let major: Bool

    static func ticks(start: Date, end: Date, span: LaneSpan) -> [LaneTick] {
        let calendar = Calendar.current
        var out: [LaneTick] = []
        if span == .day {
            var hour = calendar.dateInterval(of: .hour, for: start)?.start ?? start
            while hour <= end {
                let h = calendar.component(.hour, from: hour)
                if hour >= start, h % 3 == 0 {
                    out.append(LaneTick(date: hour, label: h == 0 ? SiteText.day(hour) : String(format: "%02d:00", h), major: h == 0))
                }
                hour = hour.addingTimeInterval(3600)
            }
        } else {
            let stride = span == .week ? 1 : 5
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
        let printed = lane.prints.filter { ($0.date ?? .distantPast) >= start && ($0.date ?? .distantPast) <= end }
        let same = printed.filter { $0.match != false }.count, differ = printed.filter { $0.match == false }.count
        VStack(alignment: .leading, spacing: 2) {
            let label = Text(lane.label).font(.system(size: 12, weight: .semibold)).lineLimit(1)
            // The mailbox name is shown whole or not at all: squeezed, it is a stray letter.
            ViewThatFits(in: .horizontal) {
                if !lane.mail.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        label
                        Text(lane.mail).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    .fixedSize()
                }
                label
            }
            Group {
                if shown.isEmpty, !printed.isEmpty, lane.checks.isEmpty {
                    // A lane that has fingerprints but no Ciallo at all.
                    Text(same > 0 || differ == 0 ? "指纹一致 \(same)" : "").foregroundStyle(.secondary)
                        + Text(same > 0 && differ > 0 ? " · " : "").foregroundStyle(.secondary)
                        + Text(differ > 0 ? (same > 0 ? "不一致 \(differ)" : "指纹不一致 \(differ)") : "").foregroundStyle(Palette.alarm)
                } else if shown.isEmpty {
                    Text("这段时间没有检测").foregroundStyle(.tertiary)
                } else {
                    Text(good > 0 || bad == 0 ? "正常 \(good)" : "").foregroundStyle(.secondary)
                        + Text(good > 0 && bad > 0 ? " · " : "").foregroundStyle(.secondary)
                        + Text(bad > 0 ? "异常 \(bad)" : "").foregroundStyle(Palette.alarm)
                }
            }
            .font(.system(size: 10.5)).monospacedDigit().lineLimit(1)
        }
        .padding(.leading, 14).padding(.trailing, 8)
        .help(lane.tip)
    }
}

private struct LaneTrack: View {
    let lane: Lane
    let start: Date
    let end: Date
    let ticks: [LaneTick]
    let hover: LaneHoverState
    @State private var guide: CGFloat?

    /// A verdict holds until the next check, but not for more than this — unless a normal check follows a normal one,
    /// then the band runs through the gap so the two join.
    private static let hold: TimeInterval = 12 * 3600
    private static let inset: CGFloat = 8

    static func x(_ date: Date, start: Date, end: Date, width: CGFloat) -> CGFloat {
        inset + CGFloat(date.timeIntervalSince(start) / max(1, end.timeIntervalSince(start))) * max(1, width - inset * 2)
    }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width, height = geo.size.height
            let main = lane.prints.isEmpty ? height / 2 : height * 0.38
            let low = height * 0.78
            let hovered = hover.current?.key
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
                    let on = hovered == Self.key(record)
                    let w: CGFloat = on ? 5 : 3.5, h: CGFloat = on ? 18 : 13
                    let color = record.verdict == .normal ? Color.primary : record.verdict == .abnormal ? Palette.alarm : Color.secondary.opacity(0.6)
                    context.fill(Path(roundedRect: CGRect(x: x - w / 2, y: main - h / 2, width: w, height: h), cornerRadius: w / 2), with: .color(color))
                }
                for print in lane.prints {
                    guard let date = print.date, date >= start, date <= end else { continue }
                    let x = Self.x(date, start: start, end: end, width: width)
                    let r: CGFloat = hovered == Self.key(print) ? 5 : 3.8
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
                if let guide {
                    context.stroke(Path { $0.move(to: CGPoint(x: guide, y: 0)); $0.addLine(to: CGPoint(x: guide, y: size.height)) },
                                   with: .color(Color.primary.opacity(0.15)), lineWidth: 0.8)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    guide = point.x
                    let next = nearest(point, width: width, main: main, low: low)
                    if next != hover.current { hover.current = next }
                case .ended:
                    guide = nil
                    if hover.current != nil { hover.current = nil }
                }
            }
        }
    }

    private static func key(_ record: CheckRecord) -> String { "c" + record.id }
    private static func key(_ record: FingerprintRecord) -> String { "f" + record.id }

    /// The mark nearest the pointer, if one is within a few points of it.
    private func nearest(_ point: CGPoint, width: CGFloat, main: CGFloat, low: CGFloat) -> LaneHover? {
        let name = lane.label
        func when(_ date: Date) -> String {
            date.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        }
        if !lane.prints.isEmpty, abs(point.y - low) < abs(point.y - main) {
            let best = lane.prints.compactMap { print in print.date.flatMap { $0 >= start && $0 <= end ? (print, abs(Self.x($0, start: start, end: end, width: width) - point.x)) : nil } }
                .filter { $0.1 <= 8 }.min { $0.1 < $1.1 }?.0
            guard let print = best, let date = print.date else { return nil }
            if let error = print.error { return LaneHover(key: Self.key(print), text: "\(name) · \(when(date)) · 指纹失败：\(error)", tint: Palette.warn) }
            let verdict = print.match.map { $0 ? "一致" : "和请求的 \(print.model ?? "模型") 不一致" } ?? ""
            let text = [name, when(date), "指纹 \(print.prediction ?? "—")", print.probability.map(SiteText.percent), verdict]
                .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
            return LaneHover(key: Self.key(print), text: text, tint: print.match == false ? Palette.alarm : nil)
        }
        let best = lane.checks.compactMap { record in record.date.flatMap { $0 >= start && $0 <= end ? (record, abs(Self.x($0, start: start, end: end, width: width) - point.x)) : nil } }
            .filter { $0.1 <= 8 }.min { $0.1 < $1.1 }?.0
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
        let text = [name, when(date), "Ciallo \(verdict)", record.first_token.map { String(format: "首字 %.1fs", $0) }, said]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return LaneHover(key: Self.key(record), text: text, tint: tint)
    }
}

private struct LaneLegend: View {
    var body: some View {
        HStack(spacing: 14) {
            item(Capsule().fill(Color.primary).frame(width: 3.5, height: 11), "正常")
            item(Capsule().fill(Palette.alarm).frame(width: 3.5, height: 11), "异常")
            item(Capsule().fill(Color.secondary.opacity(0.6)).frame(width: 3.5, height: 11), "待标记")
            item(Rectangle().fill(Color.primary.opacity(0.55)).frame(width: 6, height: 6).rotationEffect(.degrees(45)), "指纹一致")
            item(Image(systemName: "triangle.fill").font(.system(size: 7)).foregroundStyle(Palette.alarm), "指纹不一致")
            Spacer(minLength: 0)
            Text("指着标记看详情").foregroundStyle(.tertiary)
        }
        .foregroundStyle(.secondary)
    }

    private func item(_ mark: some View, _ text: String) -> some View {
        HStack(spacing: 5) { mark.frame(width: 8); Text(text) }
    }
}
