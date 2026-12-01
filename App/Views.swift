import SwiftUI
import AppKit

enum SwitcherTab: String, CaseIterable, Identifiable {
    case claude = "Claude", codex = "Codex", agy = "AGY", usage = "用量"
    var id: Self { self }
}

/// The card case: every account or relay is a card. The one in use sits in front, fully open;
/// the rest are stacked under it showing one edge. 切换 brings a card to the front.
struct SwitcherView: View {
    // Read once, then kept in view state: a launch argument (-switcher.tab, used for screenshots) outranks saved
    // defaults, so reading it on every redraw would pin the tab and make the switch unclickable.
    @State private var tab: String = {
        let saved = UserDefaults.standard.string(forKey: "switcher.tab")
        if saved == "Gemini" { return SwitcherTab.agy.rawValue }
        return saved ?? SwitcherTab.claude.rawValue
    }()
    @State private var showSettings = false
    private var claude = ClaudeStore.shared
    private var codex = CodexStore.shared
    private var antigravity = AntigravityStore.shared

    private var isCodex: Bool { tab == SwitcherTab.codex.rawValue }
    private var isAGY: Bool { tab == SwitcherTab.agy.rawValue }
    private var isUsage: Bool { tab == SwitcherTab.usage.rawValue }
    private var refreshing: Bool {
        if isUsage { return codex.refreshing || claude.refreshing }
        if isAGY { return antigravity.refreshing }
        return isCodex ? codex.refreshing : claude.refreshing
    }
    private var refreshedAt: Date? {
        if isUsage { return claude.refreshedAt }
        if isAGY { return antigravity.refreshedAt }
        return isCodex ? codex.refreshedAt : claude.refreshedAt
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Group {
                if isUsage { UsagePage() }
                else if isAGY { AGYCase() }
                else if isCodex { CodexCase() }
                else { ClaudeCase() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .overlay(alignment: .bottom) { Toast(message: isUsage || isAGY ? nil : isCodex ? codex.message : claude.message) }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.window)
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $showSettings) { SettingsSheet() }
        .onChange(of: tab) { _, value in UserDefaults.standard.set(value, forKey: "switcher.tab") }
    }

    /// Sits in the transparent title bar, clear of the window buttons; the switch stays centred.
    private var titleBar: some View {
        HStack(spacing: 0) {
            Color.clear.frame(width: 64, height: 1)
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                ForEach(SwitcherTab.allCases) { item in
                    let on = item.rawValue == tab
                    Button { withAnimation(.snappy(duration: 0.22)) { tab = item.rawValue } } label: {
                        Text(item.rawValue)
                            .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                            .foregroundStyle(on ? Palette.inkText : Color.secondary)
                            .padding(.horizontal, 11).padding(.vertical, 5)
                            .background(Capsule().fill(on ? Palette.ink : Color.clear))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 2) {
                ToolButton(symbol: "arrow.clockwise", help: refreshedAt.map { "刷新（上次 \(Fmt.time($0))）" } ?? "刷新", busy: refreshing) {
                    Task {
                        if isUsage {
                            async let a: Void = claude.refreshAll()
                            async let b: Void = codex.refreshAll()
                            async let c: Void = antigravity.refreshAll()
                            async let d: Void = UsageStore.shared.refreshAntigravity()
                            _ = await (a, b, c, d)
                        }
                        else if isAGY { await antigravity.refreshAll() }
                        else if isCodex { await codex.refreshAll() }
                        else { await claude.refreshAll() }
                    }
                }
                ToolButton(symbol: "gearshape", help: "设置") { showSettings = true }
            }
            .frame(width: 64, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .frame(height: 40)
    }
}

/// Window grey, an ink front card (inverted in dark mode) and plain back cards.
enum Palette {
    static let window = Color(light: 0xECECEE, dark: 0x1B1B1D)
    static let ink = Color(light: 0x0E0F12, dark: 0xF2F2F4)
    static let inkText = Color(light: 0xF3F4F6, dark: 0x111214)
    static let inkMuted = Color(light: 0x9BA0AA, dark: 0x6E727A)
    static let back = Color(light: 0xFFFFFF, dark: 0x2A2A2D)
    static let backDeep = Color(light: 0xF6F6F7, dark: 0x242427)
    static let link = Color(light: 0x2F6BFF, dark: 0x5B8CFF)
    static let warn = Color(light: 0xF08A24, dark: 0xF5A04A)
    static let alarm = Color(light: 0xE5484D, dark: 0xFF6A5C)
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        func ns(_ hex: UInt32) -> NSColor {
            NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                    blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
        }
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? ns(dark) : ns(light)
        })
    }
}

private struct ToolButton: View {
    let symbol: String
    let help: String
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if busy { ProgressView().controlSize(.small) } else { Image(systemName: symbol).font(.system(size: 13)) }
            }
            .frame(width: 26, height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .disabled(busy)
        .help(help)
    }
}

// MARK: Cards

/// What a card shows, independent of whether it is in front or stacked.
private struct CardModel: Identifiable {
    struct QuotaGroup {
        let title: String
        let models: String?
        let five: CodexWindow?
        let week: CodexWindow?
    }
    enum Body {
        case quota(plan: String?, five: CodexWindow?, week: CodexWindow?, credits: String?)
        case groupedQuota(plan: String?, groups: [QuotaGroup])
        case balance(host: String, amount: String?)
    }
    let id: UUID
    let kind: String          // ChatGPT, 中转
    let title: String
    let body: Body
    let note: String?         // error or "读取中"
    /// Last 30 days: yuan for a relay, tokens for a ChatGPT account. Shown on the front card only.
    var usage: UsageSeries? = nil
    var status: String? = "使用中"
}

/// The front card: fully open, ink coloured.
private struct FrontCard: View {
    let card: CardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text([card.kind, card.status].compactMap { $0 }.joined(separator: "  "))
                        .font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
                    Text(card.title).font(.system(size: 16, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                }
                Spacer(minLength: 8)
                switch card.body {
                case .quota(let plan, let five, let week, let credits):
                    badge(plan: plan, windows: [five, week], helpText: credits.map { "Credits：\($0)" } ?? "")
                case .groupedQuota(let plan, let groups):
                    badge(plan: plan, windows: groups.flatMap { [$0.five, $0.week] }, helpText: "")
                case .balance:
                    EmptyView()
                }
            }
            switch card.body {
            case .quota(_, let five, let week, let credits):
                // Both while loading; a relay that limits only one window shows just that one.
                let both = five == nil && week == nil
                if both || five != nil { Meter(label: "5 小时", window: five).padding(.top, 20) }
                if both || week != nil { Meter(label: "7 天", window: week).padding(.top, five == nil && !both ? 20 : 14) }
                if let credits {
                    HStack {
                        Text("Credits").foregroundStyle(Palette.inkMuted)
                        Spacer()
                        Text(credits).fontWeight(.semibold).monospacedDigit()
                    }
                    .font(.system(size: 11.5))
                    .padding(.top, 18)
                }
            case .groupedQuota(_, let groups):
                ForEach(Array(groups.enumerated()), id: \.offset) { index, group in
                    VStack(alignment: .leading, spacing: 0) {
                        if index > 0 {
                            Rectangle()
                                .fill(Palette.inkText.opacity(0.08))
                                .frame(height: 1)
                                .padding(.top, 16)
                        }
                        Text(group.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(Palette.inkText.opacity(0.85))
                            .padding(.top, index == 0 ? 18 : 14)
                        let both = group.five == nil && group.week == nil
                        if both || group.five != nil {
                            Meter(label: "5 小时", window: group.five).padding(.top, 10)
                        }
                        if both || group.week != nil {
                            Meter(label: "7 天", window: group.week).padding(.top, group.five == nil && !both ? 10 : 12)
                        }
                    }
                    .help(group.models ?? "")
                }
            case .balance(_, let amount):
                HStack(alignment: .lastTextBaseline) {
                    Spacer(minLength: 0)
                    // The amount always stays on one line; a long one shrinks a little before anything wraps.
                    Text(amount ?? "—").font(.system(size: 30, weight: .semibold)).monospacedDigit().kerning(-0.5)
                        .lineLimit(1).minimumScaleFactor(0.6).layoutPriority(1)
                }
                .padding(.top, 26)
            }
            if let usage = card.usage {
                UsageBars(series: usage).padding(.top, 18)
            }
            if let note = card.note {
                Text(note).font(.system(size: 11)).foregroundStyle(Palette.warn).padding(.top, 10)
            }
        }
        .foregroundStyle(Palette.inkText)
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Palette.ink))
        .shadow(color: .black.opacity(0.22), radius: 15, y: 8)
    }

    @ViewBuilder
    private func badge(plan: String?, windows: [CodexWindow?], helpText: String) -> some View {
        // A used-up window takes the plan's place with the time it comes back.
        if let back = windows.compactMap({ $0 }).filter(\.exhausted).map(\.resetAt).min() {
            Text("\(ResetText.moment(back)) 恢复").font(.system(size: 11)).monospacedDigit()
                .foregroundStyle(Palette.alarm)
                .padding(.horizontal, 9).padding(.vertical, 3)
                .background(Capsule().fill(Palette.alarm.opacity(0.16)))
                .help(ResetText.detail(back))
        } else if let plan {
            Text(plan).font(.system(size: 11))
                .padding(.horizontal, 9).padding(.vertical, 2)
                .overlay(Capsule().strokeBorder(Palette.inkText.opacity(0.28)))
                .help(helpText)
        }
    }
}

/// When a rate-limit window comes back, in the words the cards use.
enum ResetText {
    /// 20:10 today, 11月20日 otherwise.
    static func moment(_ date: Date) -> String {
        date.timeIntervalSinceNow < 86400 ? date.formatted(.dateTime.hour().minute()) : date.formatted(.dateTime.month().day())
    }
    /// 21:35 today, 11/18 otherwise: for the narrow stacked cards.
    static func short(_ date: Date) -> String {
        date.timeIntervalSinceNow < 86400 ? date.formatted(.dateTime.hour().minute()) : date.formatted(.dateTime.month(.defaultDigits).day()).replacingOccurrences(of: "月", with: "/").replacingOccurrences(of: "日", with: "")
    }
    static func countdown(to date: Date, now: Date = Date()) -> String {
        let seconds = max(0, Int(date.timeIntervalSince(now)))
        let hours = seconds / 3600, minutes = seconds % 3600 / 60
        if hours >= 24 { return "\(hours / 24) 天 \(hours % 24) 小时" }
        if hours > 0 { return "\(hours) 小时 \(minutes) 分" }
        return "\(max(minutes, 1)) 分钟"
    }
    static func detail(_ date: Date) -> String {
        "\(countdown(to: date))后恢复（\(date.formatted(.dateTime.month().day().hour().minute()))）"
    }
}

extension CodexWindow {
    /// Used up: nothing left until it resets.
    var exhausted: Bool { remaining < 0.5 && resetAt > Date() }
}

/// One rate-limit window as 20 cells; neutral until it runs low. Used up, the cells stay empty and the countdown
/// next to the label says when it comes back.
private struct Meter: View {
    let label: String
    let window: CodexWindow?

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // As wide as the widest label, so both rows' countdowns start at the same place.
                ZStack(alignment: .leading) {
                    Text("5 小时").hidden()
                    Text(label).foregroundStyle(Palette.inkMuted)
                }
                if let window, window.resetAt > Date() {
                    // Refreshes itself so the countdown never goes stale while the window is open.
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text("\(ResetText.countdown(to: window.resetAt, now: context.date))\(window.exhausted ? "后恢复" : "后重置")")
                            .font(.system(size: 11)).monospacedDigit()
                            .foregroundStyle(window.exhausted ? Palette.alarm : Palette.inkMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 4)
                if let left = window?.leftUSD {
                    Text(Fmt.usd(left))
                        .font(.system(size: 11.5)).monospacedDigit()
                        .foregroundStyle(Palette.inkMuted)
                        .lineLimit(1)
                }
                Text(window.map { "\(Int($0.remaining.rounded()))%" } ?? "—")
                    .font(.system(size: 13, weight: .semibold)).monospacedDigit()
                    .foregroundStyle(tint ?? Palette.inkText)
            }
            .font(.system(size: 11.5))
            HStack(spacing: 3) {
                ForEach(0..<20, id: \.self) { index in
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(index < lit ? (tint ?? Palette.inkText) : Palette.inkText.opacity(0.1))
                        .frame(height: 14)
                }
            }
            .help(window.map { ResetText.detail($0.resetAt) } ?? "")
        }
    }

    private var lit: Int { Int(((window?.remaining ?? 0) / 5).rounded()) }

    private var tint: Color? {
        guard let remaining = window?.remaining else { return nil }
        return remaining < 10 ? Palette.alarm : remaining < 30 ? Palette.warn : nil
    }

}

/// The last 30 days as thin bars: today brightest, the six days before it a step dimmer, the rest dim. Moving the
/// pointer over the bars picks out one day and the line underneath shows that day's amount; leaving restores the totals.
private struct UsageBars: View {
    let series: UsageSeries
    @State private var hovered: Int?

    var body: some View {
        let peak = max(series.days.max() ?? 0, 0.000001)
        VStack(spacing: 8) {
            GeometryReader { geo in
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(Array(series.days.enumerated()), id: \.offset) { index, value in
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(Palette.inkText.opacity(opacity(index)))
                            .frame(maxWidth: .infinity)
                            .frame(height: max(2, 38 * value / peak))
                    }
                }
                .frame(width: geo.size.width, height: 38, alignment: .bottom)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        hovered = min(29, max(0, Int(point.x / max(geo.size.width, 1) * 30)))
                    case .ended:
                        hovered = nil
                    }
                }
            }
            .frame(height: 38)
            Group {
                if let hovered {
                    HStack(spacing: 8) {
                        Text(label(hovered)).foregroundStyle(Palette.inkMuted)
                        Text(series.text(series.days[hovered])).fontWeight(.semibold).monospacedDigit()
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack {
                        total("今日", series.today)
                        Spacer()
                        total("7 天", series.week)
                        Spacer()
                        total("30 天", series.month)
                    }
                }
            }
            .font(.system(size: 11))
            .frame(height: 14)
        }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }

    private func opacity(_ index: Int) -> Double {
        if let hovered { return index == hovered ? 1 : 0.16 }
        return index == 29 ? 1 : index >= 23 ? 0.55 : 0.22
    }

    private func total(_ label: String, _ value: Double) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(Palette.inkMuted)
            Text(series.text(value)).fontWeight(.semibold).monospacedDigit()
        }
    }

    private func label(_ index: Int) -> String {
        if index == 29 { return "今天" }
        if index == 28 { return "昨天" }
        let day = Calendar.current.date(byAdding: .day, value: index - 29, to: Date())!
        return day.formatted(.dateTime.month().day().weekday(.abbreviated))
    }
}

/// One window on a stacked card, as wide as the card: 20 cells, neutral until it runs low. Used up, the row becomes a
/// red line ending in the time it comes back, still the width of the cells so its right edge meets the last cell.
private struct MiniRow: View {
    let window: CodexWindow?
    /// Only the 5-hour row names its reset time; a used-up 7-day row is just the line.
    let showsReset: Bool

    var body: some View {
        Group {
            if let window, window.exhausted {
                HStack(spacing: 8) {
                    Rectangle().fill(Palette.alarm.opacity(0.45)).frame(minWidth: 0, maxWidth: .infinity).frame(height: 1)
                    if showsReset {
                        Text("\(ResetText.short(window.resetAt)) 恢复").font(.system(size: 10.5)).monospacedDigit()
                            .foregroundStyle(Palette.alarm).fixedSize()
                    }
                }
            } else {
                let remaining = window?.remaining ?? 0
                let lit = Int((remaining / 5).rounded())
                let tint: Color = window == nil ? .primary : remaining < 10 ? Palette.alarm : remaining < 30 ? Palette.warn : .primary
                HStack(spacing: 2.5) {
                    ForEach(0..<20, id: \.self) { index in
                        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                            .fill(index < lit ? tint.opacity(0.85) : Color.primary.opacity(0.1))
                            .frame(maxWidth: .infinity).frame(height: 7)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 10)
    }
}

/// A stacked card: its top edge tucks under the card above.
private struct BackCard: View {
    let card: CardModel
    let deep: Bool
    let onSwitch: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.kind).font(.system(size: 11)).foregroundStyle(.secondary)
                    Text(card.title).font(.system(size: 14, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    if !isQuota {
                        Text(summary).font(.system(size: summaryIsNote ? 11.5 : 16, weight: summaryIsNote ? .regular : .semibold))
                            .monospacedDigit().foregroundStyle(summaryIsNote ? Color.secondary : Color.primary)
                            .lineLimit(1).fixedSize()
                    }
                    Button("切换", action: onSwitch)
                        .buttonStyle(.plain)
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Palette.link)
                        .fixedSize()
                }
            }
            if case .quota(_, let five, let week, _) = card.body {
                if five != nil || week != nil {
                    // Same order as the front card: 5 hours above 7 days. Exact numbers on hover.
                    VStack(spacing: 5) {
                        if week == nil || five != nil { MiniRow(window: five, showsReset: true) }
                        if let week { MiniRow(window: week, showsReset: five == nil) }
                    }
                    .help(quotaHelp(five: five, week: week))
                } else {
                    Text(card.note ?? "读取中").font(.system(size: 11.5)).foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 18).padding(.top, 24).padding(.bottom, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(deep ? Palette.backDeep : Palette.back))
        .shadow(color: .black.opacity(0.07), radius: 8, y: 4)
    }

    private var isQuota: Bool {
        switch card.body {
        case .quota, .groupedQuota: return true
        case .balance: return false
        }
    }

    private func quotaHelp(five: CodexWindow?, week: CodexWindow?) -> String {
        func line(_ label: String, _ window: CodexWindow?) -> String? {
            guard let window else { return nil }
            let reset = window.resetAt > Date() ? "，\(ResetText.detail(window.resetAt))" : ""
            let amount = window.leftUSD.map { "（\(Fmt.usd($0))）" } ?? ""
            return "\(label)剩余 \(Int(window.remaining.rounded()))%\(amount)\(reset)"
        }
        let lines = [line("5 小时", five), line("7 天", week)].compactMap { $0 }
        return lines.isEmpty ? "5 小时 —" : lines.joined(separator: "\n")
    }

    private var summaryIsNote: Bool {
        if case .balance(_, let amount) = card.body { return amount == nil }
        return true
    }

    private var summary: String {
        if case .balance(_, let amount) = card.body { return amount ?? card.note ?? "—" }
        return ""
    }
}

/// The front card and the stack, in one list so a switch animates the cards into their new places.
private struct CardCase<Menu: View>: View {
    let cards: [CardModel]
    let activeID: UUID?
    let switchTo: (UUID) -> Void
    @ViewBuilder let menu: (UUID) -> Menu

    var body: some View {
        let ordered = cards.filter { $0.id == activeID } + cards.filter { $0.id != activeID }
        VStack(spacing: 0) {
            ForEach(Array(ordered.enumerated()), id: \.element.id) { index, card in
                Group {
                    if card.id == activeID {
                        FrontCard(card: card)
                    } else {
                        BackCard(card: card, deep: index % 2 == 0) { switchTo(card.id) }
                            .padding(.top, index == 0 ? 0 : -10)
                    }
                }
                .zIndex(Double(ordered.count - index))
                .contextMenu { menu(card.id) }
                .transition(.opacity)
            }
        }
        .animation(.spring(response: 0.42, dampingFraction: 0.82), value: ordered.map(\.id))
    }
}

/// What the dashed slot opens into: an ink card listing what can be added.
private struct AddChoices: View {
    let close: () -> Void
    let choices: [(title: String, detail: String, enabled: Bool, action: () -> Void)]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("添加").font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
                Spacer()
                Button(action: close) {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Palette.inkMuted)
                        .frame(width: 20, height: 20).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
            }
            .padding(.bottom, 4)
            ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                if index > 0 { Rectangle().fill(Palette.inkText.opacity(0.12)).frame(height: 1) }
                Button { close(); choice.action() } label: {
                    HStack(alignment: .firstTextBaseline) {
                        Text(choice.title).font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Text(choice.detail).font(.system(size: 11.5)).foregroundStyle(Palette.inkMuted)
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Palette.inkMuted)
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!choice.enabled)
                .opacity(choice.enabled ? 1 : 0.4)
            }
        }
        .foregroundStyle(Palette.inkText)
        .padding(.horizontal, 18).padding(.top, 14).padding(.bottom, 6)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Palette.ink))
        .shadow(color: .black.opacity(0.22), radius: 15, y: 8)
    }
}

/// The dashed slot at the bottom of the case.
private struct AddSlot<Label: View>: View {
    @ViewBuilder let label: Label

    var body: some View {
        label
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4])))
            .contentShape(Rectangle())
    }
}

/// A store's toast message lives only as long as the toast shows it. Left standing, it would come back every time
/// the tab switches, since the toast sees the other tab's message as a new one.
enum MessageExpiry {
    static let seconds: Double = 6

    @MainActor static func schedule(_ message: String?, clear: @escaping @MainActor () -> Void) -> Task<Void, Never>? {
        guard message != nil else { return nil }
        return Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled { clear() }
        }
    }
}

/// The result of the last action, shown briefly at the bottom.
private struct Toast: View {
    let message: String?
    @State private var shown: String?

    var body: some View {
        Group {
            if let shown {
                Text(shown)
                    .font(.system(size: 12))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 4)
                    .padding(.horizontal, 16).padding(.bottom, 80)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .onTapGesture { withAnimation(.easeOut(duration: 0.2)) { self.shown = nil } }
            }
        }
        .task(id: message) {
            guard let message else { withAnimation(.easeIn(duration: 0.25)) { shown = nil }; return }
            withAnimation(.easeOut(duration: 0.2)) { shown = message }
            try? await Task.sleep(for: .seconds(MessageExpiry.seconds))
            withAnimation(.easeIn(duration: 0.25)) { if shown == message { shown = nil } }
        }
    }
}

private struct CaseLayout<Cards: View, Footer: View>: View {
    @ViewBuilder let cards: Cards
    @ViewBuilder let footer: Footer

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                cards
                    .padding(.horizontal, 16).padding(.top, 6).padding(.bottom, 24)
            }
            .scrollIndicators(.never)
            footer
                .padding(.horizontal, 16).padding(.bottom, 16).padding(.top, 4)
        }
    }
}

// MARK: Claude

private struct ClaudeCase: View {
    @Bindable var store = ClaudeStore.shared
    @State private var editing: ClaudeProvider?
    @State private var deleting: ClaudeProvider?
    @State private var adding = false

    private var cards: [CardModel] {
        store.providers.map { provider in
            let amount = store.balances[provider.id].map { Fmt.yuanDown($0.credit * provider.cnyPerUnit, 2) }
            // A seat with 5-hour / weekly limits reads like a ChatGPT account; a pay-as-you-go key shows its balance.
            let body: CardModel.Body = store.quotas[provider.id].map { .quota(plan: $0.plan, five: $0.fiveHour, week: $0.week, credits: nil) }
                ?? .balance(host: provider.root?.host ?? "地址无效", amount: amount)
            return CardModel(id: provider.id, kind: "中转", title: provider.displayName,
                             body: body,
                             note: amount == nil ? store.errors[provider.id] : nil,
                             usage: UsageStore.shared.series(relay: provider.id, ratio: provider.cnyPerUnit))
        }
    }

    var body: some View {
        CaseLayout {
            if store.providers.isEmpty {
                Text("还没有中转。添加一个 Anthropic 兼容的地址和 Key。")
                    .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity).padding(.top, 80)
            } else {
                CardCase(cards: cards, activeID: store.activeID, switchTo: { store.switchTo($0) }) { id in
                    menu(id)
                }
            }
        } footer: {
            // Same add card as Codex's.
            Group {
                if adding {
                    AddChoices(close: { adding = false }, choices: [
                        ("中转", "填地址和 Key", true, { editing = ClaudeProvider() }),
                    ])
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)))
                } else {
                    Button { adding = true } label: { AddSlot { Text("＋ 添加中转") } }
                        .buttonStyle(.plain)
                        .transition(.opacity)
                }
            }
            .animation(.snappy(duration: 0.22), value: adding)
        }
        .sheet(item: $editing) { ClaudeProviderEditor(provider: $0) }
        .confirmationDialog("删除「\(deleting?.displayName ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("删除", role: .destructive) { if let deleting { store.delete(deleting.id) } }
        } message: { Text("只删除保存的地址和 Key，聊天记录不受影响。") }
    }

    @ViewBuilder private func menu(_ id: UUID) -> some View {
        if let provider = store.providers.first(where: { $0.id == id }) {
            let inUse = id == store.activeID
            if !inUse { Button("切换") { store.switchTo(id) } }
            Button("编辑…") { editing = provider }
            Button("刷新余额") { Task { await store.refresh(provider) } }
            Divider()
            Button("删除…", role: .destructive) { deleting = provider }.disabled(inUse)
        }
    }
}

// MARK: Codex

private struct CodexCase: View {
    @Bindable var store = CodexStore.shared
    @State private var editing: CodexProfile?
    @State private var renaming: CodexProfile?
    @State private var newName = ""
    @State private var deleting: CodexProfile?
    @State private var signingIn: Sub2APISignIn?
    @State private var records: CodexProfile?
    @State private var adding = false

    private var cards: [CardModel] {
        store.profiles.map { profile in
            switch profile.kind {
            case .official:
                let quota = store.quotas[profile.id]
                let credits = quota.flatMap { q -> String? in
                    if q.unlimitedCredits { return "无限" }
                    guard let c = q.credits, c > 0 else { return nil }
                    return c.formatted(.number.precision(.fractionLength(0)))
                }
                return CardModel(id: profile.id, kind: "ChatGPT", title: profile.displayName,
                                 body: .quota(plan: (quota?.plan ?? profile.plan)?.capitalized, five: quota?.fiveHour, week: quota?.week, credits: credits),
                                 note: store.errors[profile.id] ?? (quota == nil ? "读取中" : nil),
                                 usage: UsageStore.shared.series(account: profile.accountID))
            case .relay:
                let amount = store.balances[profile.id].map { Fmt.yuanDown($0.credit * profile.cnyPerUnit, 2) }
                return CardModel(id: profile.id, kind: profile.connectsDirectly ? "Lazymice" : "中转", title: profile.displayName,
                                 body: .balance(host: profile.root?.host ?? "地址无效", amount: amount),
                                 note: amount == nil ? store.errors[profile.id] : nil,
                                 usage: UsageStore.shared.series(relay: profile.id, ratio: profile.cnyPerUnit))
            }
        }
    }

    var body: some View {
        CaseLayout {
            VStack(spacing: 14) {
                if store.pendingLogin {
                    HStack {
                        Text("在 Codex 里登录另一个账号，完成后会出现在这里。").font(.system(size: 12)).foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                        Button("取消") { store.cancelLogin() }.buttonStyle(.plain).font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.link)
                    }
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Palette.back))
                }
                if store.profiles.isEmpty && !store.pendingLogin {
                    Text("在 Codex 里登录 ChatGPT 账号后，它会自动出现在这里。\n也可以在下方用 Lazymice 账号登录。")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity).padding(.top, 80)
                } else {
                    CardCase(cards: cards, activeID: store.activeID, switchTo: { store.switchTo($0) }) { id in
                        menu(id)
                    }
                }
            }
        } footer: {
            Group {
                if adding {
                    AddChoices(close: { adding = false }, choices: [
                        ("Lazymice中转", "登录或注册", true, { signingIn = Sub2APISignIn() }),
                        ("官方订阅", "在 Codex 里登录", !store.pendingLogin, { store.beginLogin() }),
                    ])
                    .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .bottom)))
                } else {
                    Button { adding = true } label: { AddSlot { Text("＋ 添加账号") } }
                        .buttonStyle(.plain)
                        .transition(.opacity)
                }
            }
            .animation(.snappy(duration: 0.22), value: adding)
        }
        .sheet(item: $editing) { CodexRelayEditor(profile: $0) }
        .sheet(item: $signingIn) { Sub2APILoginSheet(email: $0.email) }
        .sheet(item: $records) { profile in
            Sub2APIRecordsSheet(profile: profile) { records = nil; signingIn = Sub2APISignIn(email: profile.sub2apiEmail.map(Sub2API.shortName) ?? "") }
        }
        .alert("重命名", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("名称", text: $newName)
            Button("保存") { if let renaming { store.rename(renaming.id, to: newName) } }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("删除「\(deleting?.displayName ?? "")」？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("删除", role: .destructive) { if let deleting { store.delete(deleting.id) } }
        } message: { Text("只删除保存的登录信息或 Key，聊天记录不受影响。") }
    }

    @ViewBuilder private func menu(_ id: UUID) -> some View {
        if let profile = store.profiles.first(where: { $0.id == id }) {
            let inUse = id == store.activeID
            if !inUse { Button("切换") { store.switchTo(id) } }
            if profile.isSub2API {
                Button("使用记录…") { records = profile }
                Button("重新登录…") { signingIn = Sub2APISignIn(email: profile.sub2apiEmail.map(Sub2API.shortName) ?? "") }
            }
            if profile.kind == .relay { Button("编辑…") { editing = profile } }
            Button("重命名…") { newName = profile.name; renaming = profile }
            Button(profile.kind == .relay ? "刷新余额" : "刷新额度") { Task { await store.refresh(profile) } }
            Divider()
            Button("删除…", role: .destructive) { deleting = profile }.disabled(inUse)
        }
    }
}

// MARK: AGY

private struct AGYCase: View {
    @Bindable var store = AntigravityStore.shared
    private static let cardID = UUID()

    var body: some View {
        CaseLayout {
            if let status = store.status {
                FrontCard(card: CardModel(
                    id: Self.cardID,
                    kind: "Antigravity",
                    title: status.email ?? "Antigravity",
                    body: .groupedQuota(
                        plan: status.plan,
                        groups: status.groups.map {
                            CardModel.QuotaGroup(title: $0.name, models: $0.models, five: fresh($0.fiveHour), week: fresh($0.week))
                        }
                    ),
                    note: store.live ? nil : "\(store.error ?? "未连接") · 显示 \(Fmt.time(status.readAt)) 的数据",
                    status: store.live ? "使用中" : "未连接"
                ))
            } else {
                VStack(spacing: 8) {
                    Text("打开 Antigravity 后，这里会显示 Gemini 和 Claude / GPT 的 5 小时 / 7 天额度。")
                        .multilineTextAlignment(.center)
                        .font(.system(size: 12.5)).foregroundStyle(.secondary)
                    if let error = store.error {
                        Text(error)
                            .multilineTextAlignment(.center)
                            .font(.system(size: 11.5)).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 80)
            }
        } footer: {
            EmptyView()
        }
    }

    private func fresh(_ window: CodexWindow?) -> CodexWindow? {
        guard let window else { return nil }
        if window.resetAt <= Date() {
            return CodexWindow(usedPercent: 0, seconds: window.seconds, resetAt: window.resetAt)
        }
        return window
    }
}

// MARK: Settings

private struct SettingsSheet: View {
    @Bindable var prefs = Prefs.shared
    @Bindable var codex = CodexStore.shared
    @State private var autoCheck = Updates.shared.automaticallyChecksForUpdates
    @Environment(\.dismiss) private var dismiss

    private var version: String {
        let info = Bundle.main.infoDictionary
        return "\(info?["CFBundleShortVersionString"] as? String ?? "—")（\(info?["CFBundleVersion"] as? String ?? "—")）"
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if BuildInfo.isDev {
                    Section {
                        LabeledContent("当前版本") {
                            Text("\(version) · 开发版").foregroundStyle(.secondary).monospacedDigit()
                        }
                    } header: {
                        Text("版本")
                    } footer: {
                        Text("本机开发者版与正式版独立共存，不检查或接收线上更新。").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Section("更新") {
                        Toggle("自动检查更新", isOn: $autoCheck)
                            .onChange(of: autoCheck) { _, on in Updates.shared.automaticallyChecksForUpdates = on }
                        LabeledContent("当前版本") {
                            HStack {
                                Text(version).foregroundStyle(.secondary).monospacedDigit()
                                Button("检查更新") { Updates.shared.checkForUpdates(nil) }
                            }
                        }
                    }
                }
                Section {
                    Toggle("窗口始终置顶", isOn: $prefs.onTop)
                    Toggle("登录时打开", isOn: $prefs.launchAtLogin)
                } footer: {
                    if codex.relays.contains(where: { !$0.connectsDirectly }) {
                        Text("Codex 使用第三方中转时经本应用转发，保持它运行。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            HStack { Spacer(); Button("完成") { dismiss() }.keyboardShortcut(.defaultAction) }
                .padding(.horizontal, 20).padding(.bottom, 16)
        }
        .frame(width: 380, height: 300)
    }
}

// MARK: Editors

/// Shared layout for the two relay editors: the same ink card as the Lazymice sign-in.
private struct RelayForm: View {
    let kind: String
    let title: String
    @Binding var name: String
    @Binding var baseURL: String
    @Binding var key: String
    @Binding var accessToken: String
    @Binding var ratio: Double
    let keySaved: Bool
    let accessSaved: Bool
    let valid: Bool
    let canSave: Bool
    let failed: Bool
    let save: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(kind).font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
            Text(title).font(.system(size: 16, weight: .semibold)).padding(.top, 3)
            field("名称") { TextField("", text: $name, prompt: hint("可选")) }
            field("地址") { TextField("", text: $baseURL, prompt: hint("https://example.com")) }
            field("Key") { SecureField("", text: $key, prompt: hint(keySaved ? "已保存，输入新的以替换" : "粘贴 API Key")) }
            field("访问令牌") { SecureField("", text: $accessToken, prompt: hint(accessSaved ? "已保存，输入新的以替换" : "可选")) }
                .help("new-api 中转（如 corecode）的系统访问令牌，在网站「个人设置 → 安全设置」生成。填了能显示近 30 天每天的花费；不填就从切号开始记录的那天起，按余额变化估算。")
            field("充值比例") {
                HStack(spacing: 6) {
                    Text("¥").foregroundStyle(Palette.inkMuted)
                    TextField("", value: $ratio, format: .number.precision(.fractionLength(0...4)))
                        .frame(width: 48)
                    Text("换 1 额度").foregroundStyle(Palette.inkMuted)
                    Spacer(minLength: 0)
                }
            }
            .help("充多少人民币得到 1 个额度，用来把余额换算成人民币。")
            if !baseURL.isEmpty && !valid {
                note("地址需要以 https:// 开头。")
            } else if failed {
                note("没能保存，检查一下本机文件权限。")
            }
            HStack(spacing: 14) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Palette.inkMuted)
                    .keyboardShortcut(.cancelAction)
                Button(action: save) {
                    Text("保存")
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.ink)
                        .padding(.horizontal, 18).padding(.vertical, 7)
                        .background(Capsule().fill(Palette.inkText))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
                .opacity(canSave ? 1 : 0.4)
            }
            .padding(.top, 22)
        }
        .foregroundStyle(Palette.inkText)
        .tint(Palette.inkText)
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.ink)
        .frame(width: 360)
        .presentationBackground(Palette.ink)
        .animation(.snappy(duration: 0.22), value: valid)
        .animation(.snappy(duration: 0.22), value: failed)
    }

    private func hint(_ text: String) -> Text { Text(text).foregroundStyle(Palette.inkMuted.opacity(0.7)) }

    private func note(_ text: String) -> some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(Palette.alarm).padding(.top, 12)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func field<Input: View>(_ label: String, @ViewBuilder input: () -> Input) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
            input()
                .textFieldStyle(.plain).labelsHidden()
                .font(.system(size: 13.5))
                .frame(minHeight: 20)
            Rectangle().fill(Palette.inkText.opacity(0.18)).frame(height: 1)
        }
        .padding(.top, 14)
    }
}

struct ClaudeProviderEditor: View {
    @State var provider: ClaudeProvider
    @State private var key = ""
    @State private var accessToken = ""
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    private let store = ClaudeStore.shared

    private var isNew: Bool { !store.providers.contains { $0.id == provider.id } }
    private var keySaved: Bool { !isNew && store.hasKey(provider) }

    var body: some View {
        RelayForm(kind: "Claude 中转", title: isNew ? "添加" : "编辑",
                  name: $provider.name, baseURL: $provider.baseURL, key: $key, accessToken: $accessToken, ratio: $provider.cnyPerUnit,
                  keySaved: keySaved, accessSaved: !isNew && Secrets.get(provider.accessAccount) != nil, valid: provider.root != nil,
                  canSave: provider.root != nil && provider.cnyPerUnit > 0 && (keySaved || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                  failed: failed) {
            if store.save(provider, key: key, accessToken: accessToken) { dismiss() } else { failed = true }
        }
    }
}

struct CodexRelayEditor: View {
    @State var profile: CodexProfile
    @State private var key = ""
    @State private var accessToken = ""
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss
    private let store = CodexStore.shared

    private var isNew: Bool { !store.profiles.contains { $0.id == profile.id } }
    private var keySaved: Bool { !isNew && store.storedKey(profile) }

    var body: some View {
        RelayForm(kind: "Codex 中转", title: isNew ? "添加" : "编辑",
                  name: $profile.name, baseURL: $profile.baseURL, key: $key, accessToken: $accessToken, ratio: $profile.cnyPerUnit,
                  keySaved: keySaved, accessSaved: !isNew && Secrets.get(profile.accessAccount) != nil, valid: profile.root != nil,
                  canSave: profile.root != nil && profile.cnyPerUnit > 0 && (keySaved || !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty),
                  failed: failed) {
            if store.saveRelay(profile, key: key, accessToken: accessToken) { dismiss() } else { failed = true }
        }
    }
}

// MARK: Lazymice relay

struct Sub2APISignIn: Identifiable {
    let id = UUID()
    var email = ""
}

/// Sign in or sign up on the Lazymice relay; 切号 then opens a key and switches Codex to it.
struct Sub2APILoginSheet: View {
    @State var email: String
    @State private var signUp = false
    @State private var password = ""
    @State private var invitation = ""
    @State private var code = ""
    @State private var tempToken: String?
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss
    private let store = CodexStore.shared

    private var ready: Bool {
        let mail = email.trimmingCharacters(in: .whitespaces)
        if tempToken != nil { return code.trimmingCharacters(in: .whitespaces).count == 6 }
        guard !mail.isEmpty, mail != "@", password.count >= (signUp ? 6 : 1) else { return false }
        return !signUp || !invitation.trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Same look as the front card: an ink card, thin underlined fields, the main button in reverse.
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Lazymice 中转").font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
            Text(tempToken != nil ? "两步验证" : signUp ? "注册" : "登录")
                .font(.system(size: 16, weight: .semibold)).padding(.top, 3)
            if tempToken == nil {
                HStack(spacing: 2) {
                    modeButton("登录", on: !signUp) { signUp = false }
                    modeButton("注册", on: signUp) { signUp = true }
                }
                .padding(2)
                .background(Capsule().fill(Palette.inkText.opacity(0.08)))
                .padding(.top, 16)
                field("用户名") { TextField("", text: $email) }
                field("密码") { SecureField("", text: $password) }
                if signUp { field("邀请码") { TextField("", text: $invitation) } }
            } else {
                field("验证码") { TextField("", text: $code) }
            }
            if let error {
                Text(error).font(.system(size: 11.5)).foregroundStyle(Palette.alarm).padding(.top, 12)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                if busy { ProgressView().controlSize(.small).tint(Palette.inkText) }
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(.plain).font(.system(size: 12.5)).foregroundStyle(Palette.inkMuted)
                    .keyboardShortcut(.cancelAction)
                Button(action: submit) {
                    Text(signUp && tempToken == nil ? "注册并登录" : "登录")
                        .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(Palette.ink)
                        .padding(.horizontal, 18).padding(.vertical, 7)
                        .background(Capsule().fill(Palette.inkText))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.defaultAction)
                .disabled(!ready || busy)
                .opacity(!ready || busy ? 0.4 : 1)
            }
            .padding(.top, 22)
        }
        .foregroundStyle(Palette.inkText)
        .tint(Palette.inkText)
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.ink)
        .frame(width: 360)
        .presentationBackground(Palette.ink)
        .animation(.snappy(duration: 0.22), value: signUp)
        .animation(.snappy(duration: 0.22), value: tempToken)
        .animation(.snappy(duration: 0.22), value: error)
    }

    private func modeButton(_ title: String, on: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12.5, weight: on ? .semibold : .regular))
                .foregroundStyle(on ? Palette.ink : Palette.inkMuted)
                .padding(.horizontal, 16).padding(.vertical, 5)
                .background(Capsule().fill(on ? Palette.inkText : Color.clear))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private func field<Input: View>(_ label: String, @ViewBuilder input: () -> Input) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(label).font(.system(size: 11)).foregroundStyle(Palette.inkMuted)
            input()
                .textFieldStyle(.plain).labelsHidden()
                .font(.system(size: 13.5))
                .frame(minHeight: 20)
            Rectangle().fill(Palette.inkText.opacity(0.18)).frame(height: 1)
        }
        .padding(.top, 14)
    }

    private func submit() {
        let mail = Sub2API.account(email)
        busy = true; error = nil
        Task {
            defer { busy = false }
            let result: Result<Sub2API.Tokens, Sub2API.Failure>
            if let tempToken {
                result = await Sub2API.login2FA(tempToken: tempToken, code: code.trimmingCharacters(in: .whitespaces))
            } else if signUp {
                result = await Sub2API.register(email: mail, password: password, invitation: invitation.trimmingCharacters(in: .whitespaces))
            } else {
                switch await Sub2API.login(email: mail, password: password) {
                case .success(.needsCode(let temp)): tempToken = temp; return
                case .success(.tokens(let tokens)): result = .success(tokens)
                case .failure(let failure): result = .failure(failure)
                }
            }
            switch result {
            case .success(let tokens):
                if let message = await store.connectSub2API(email: mail, tokens: tokens) { error = message } else { dismiss() }
            case .failure(let failure):
                error = failure.message
            }
        }
    }
}

/// The newest requests made with a Lazymice key.
struct Sub2APIRecordsSheet: View {
    let profile: CodexProfile
    let signInAgain: () -> Void
    @State private var records: [Sub2API.Record]?
    @State private var error: String?
    @State private var expired = false
    @State private var loading = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("使用记录").font(.headline)
                    Text(profile.sub2apiEmail.map(Sub2API.shortName) ?? profile.displayName).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("刷新") { Task { await load() } }.disabled(loading)
            }
            .padding(16)
            Divider()
            Group {
                if let error {
                    VStack(spacing: 10) {
                        Text(error).foregroundStyle(.secondary)
                        if expired { Button("重新登录", action: signInAgain) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let records, records.isEmpty {
                    Text("还没有请求。").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let records {
                    List(records) { RecordRow(record: $0) }.listStyle(.plain)
                } else {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            Divider()
            HStack {
                if let records, !records.isEmpty {
                    Text("最近 \(records.count) 条，共 \(Self.usd(records.reduce(0) { $0 + $1.cost }))").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 440, height: 480)
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        switch await CodexStore.shared.sub2apiRecords(profile) {
        case .success(let rows): records = rows; error = nil; expired = false
        case .failure(let failure): error = failure.message; expired = failure.status == 401
        }
    }

    static func usd(_ value: Double) -> String {
        "$" + value.formatted(.number.precision(.fractionLength(value >= 1 ? 2 : 4)))
    }

    private struct RecordRow: View {
        let record: Sub2API.Record

        var body: some View {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(record.model).font(.system(size: 12.5, weight: .medium)).lineLimit(1)
                    Text(record.at.formatted(.dateTime.month(.twoDigits).day(.twoDigits).hour().minute().second()))
                        .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(Sub2APIRecordsSheet.usd(record.cost)).font(.system(size: 12.5, weight: .semibold)).monospacedDigit()
                    Text("输入 \(Self.tokens(record.input + record.cached))  输出 \(Self.tokens(record.output))")
                        .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
                        .help(record.cached > 0 ? "其中缓存命中 \(Self.tokens(record.cached))" : "")
                }
            }
            .padding(.vertical, 3)
        }

        static func tokens(_ n: Int) -> String {
            n >= 1_000_000 ? String(format: "%.1fM", Double(n) / 1_000_000) : n >= 1000 ? String(format: "%.1fk", Double(n) / 1000) : String(n)
        }
    }
}
