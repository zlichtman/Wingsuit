import AppKit
import Sparkle

/// Wingsuit's updates, by Sparkle, set up the same way as the owner's other apps. It reads the
/// feed at `SUFeedURL` (Info.plist), checks each download against `SUPublicEDKey` and the app's
/// code signature, shows the standard update notice, and installs. Automatic checks and automatic
/// downloads are on. No account, token or sign-in is involved.
///
/// Wingsuit adds two rules. A build made on this Mac for development never updates itself, so a
/// release can never replace work in progress. And an update never relaunches the app while it
/// is answering or carrying out a task; the relaunch waits until it is idle.
@MainActor
final class Updates: NSObject, NSMenuItemValidation {
    static let shared = Updates()

    private(set) var controller: SPUStandardUpdaterController?
    /// Says whether Wingsuit is in the middle of an answer or a task.
    var isWorking: (@MainActor () -> Bool)?

    private override init() { super.init() }

    /// Whether this build may update: a released build that has a feed and the key its updates
    /// are checked against.
    static var isConfigured: Bool {
        let info = Bundle.main.infoDictionary
        let development = info?["WingsuitDevelopmentBuild"] as? Bool ?? false
        return !development && hasFeedAndKey
    }

    static var hasFeedAndKey: Bool {
        let info = Bundle.main.infoDictionary
        let feed = info?["SUFeedURL"] as? String ?? ""
        let key = info?["SUPublicEDKey"] as? String ?? ""
        return feed.hasPrefix("https://") && !key.isEmpty
    }

    /// Starts Sparkle's scheduled checks. Called once at launch; does nothing in a development
    /// build.
    func start() {
        guard controller == nil, Self.isConfigured else {
            debugLog("updates: off in this build")
            return
        }
        begin()
    }

    /// Starts the updater and says whether Sparkle accepted this app as it is built.
    @discardableResult
    func begin() -> String? {
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        do {
            try controller.updater.start()
            self.controller = controller
            debugLog("updates: on, feed \(controller.updater.feedURL?.absoluteString ?? "none")")
            return nil
        } catch {
            debugLog("updates: could not start: \(error.localizedDescription)")
            return error.localizedDescription
        }
    }

    var canCheckForUpdates: Bool { controller?.updater.canCheckForUpdates ?? false }

    /// The standard "Check for Updates" in the app menu.
    @objc func checkForUpdates(_ sender: Any?) {
        controller?.checkForUpdates(sender)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { canCheckForUpdates }

}

/// Sparkle hands over a plain closure and expects it back on the main thread, where it is called.
private struct InstallHandler: @unchecked Sendable {
    let run: () -> Void
}

extension Updates: SPUUpdaterDelegate {
    /// Holds the relaunch back while Wingsuit is working, then lets it go once it is idle.
    nonisolated func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                             untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        let handler = InstallHandler(run: installHandler)
        return MainActor.assumeIsolated {
            guard isWorking?() == true else { return false }
            Task { @MainActor [weak self] in
                while self?.isWorking?() == true {
                    try? await Task.sleep(for: .seconds(2))
                }
                handler.run()
            }
            return true
        }
    }
}
