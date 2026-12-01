import AppKit
import Sparkle

enum BuildInfo {
    static let isDev = Bundle.main.object(forInfoDictionaryKey: "SwapdeckDev") as? Bool == true
    static let appName = isDev ? "切号 Dev" : "切号"
}

/// Sparkle: checks the appcast on GitHub (every 6 hours and from 检查更新…), shows what changed and installs on
/// the user's say-so. Updates are accepted only when signed with the release key (SUPublicEDKey).
/// Disabled completely in Swapdeck Dev so local dev builds never poll or get overwritten by public releases.
@MainActor
final class Updates: NSObject, SPUUpdaterDelegate {
    static let shared = Updates()

    private(set) lazy var controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: nil)
    var updater: SPUUpdater { controller.updater }

    var automaticallyChecksForUpdates: Bool {
        get { BuildInfo.isDev ? false : updater.automaticallyChecksForUpdates }
        set { guard !BuildInfo.isDev else { return }; updater.automaticallyChecksForUpdates = newValue }
    }

    func start() {
        guard !BuildInfo.isDev else { return }
        _ = controller
    }

    @objc func checkForUpdates(_ sender: Any?) {
        guard !BuildInfo.isDev else { return }
        controller.checkForUpdates(sender)
    }

    /// For testing a release before it is public: `defaults write com.lazymice.swapdeck debug.feedURL <url>`.
    nonisolated func feedURLString(for updater: SPUUpdater) -> String? {
        UserDefaults.standard.string(forKey: "debug.feedURL")
    }
}
