import SwiftUI
import Observation

/// The one timer every page reads on: each minute Claude, Codex, Antigravity and (Dev edition) 站点 are read
/// together, whichever page is showing, so their numbers are of the same moment and one ring counts down for all.
/// A refresh button is a beat ahead of time: it reads everything and starts the minute again.
@Observable @MainActor
final class RefreshClock {
    static let shared = RefreshClock()
    static let interval: TimeInterval = 60

    /// When the next beat is due, while the clock runs.
    private(set) var next: Date?
    private(set) var busy = false
    private var loop: Task<Void, Never>?
    private var awake: NSObjectProtocol?
    /// 站点's sign-in is looked for once; after that only a signed-in site is read.
    private var lookedForSite = false

    /// Runs until `stop`, the first beat at once. App Nap is held off meanwhile, so a hidden window stays on time.
    func start() {
        guard loop == nil else { return }
        awake = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "定时刷新额度和站点数据")
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if Date() >= (self.next ?? .distantPast) { await self.beat() }
                // Asleep until the next beat. A refresh button moves it later: waking at the old time, the loop
                // just sleeps the rest. At least a second, in case this beat was skipped for one already running.
                let wait = max(1, (self.next ?? .distantPast).timeIntervalSinceNow)
                try? await Task.sleep(for: .seconds(wait))
            }
        }
    }

    func stop() {
        loop?.cancel(); loop = nil; next = nil
        if let awake { ProcessInfo.processInfo.endActivity(awake); self.awake = nil }
    }

    /// Reads everything now. The minute is counted from the start of the beat, so beats stay a minute apart
    /// however long the reads take.
    func beat() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        if loop != nil { next = Date().addingTimeInterval(Self.interval) }
        async let a: Void = ClaudeStore.shared.refreshAll()
        async let b: Void = CodexStore.shared.refreshAll()
        async let c: Void = AntigravityStore.shared.refreshAll()
        async let d: Void = site()
        _ = await (a, b, c, d)
    }

    private func site() async {
        guard AdminStore.available else { return }
        let admin = AdminStore.shared
        if !admin.signedIn, !lookedForSite { lookedForSite = true; await admin.detect() }
        await admin.refresh()
    }
}
