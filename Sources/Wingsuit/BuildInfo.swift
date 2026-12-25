import Foundation

/// Which code this copy of Wingsuit was built from, as Scripts/build-app.sh writes it into the
/// app's Info.plist, for Settings to show. A plain `swift build` has no Info.plist and no record.
enum BuildInfo {
    private static func value(_ key: String) -> Any? { Bundle.main.object(forInfoDictionaryKey: key) }

    static var version: String { value("CFBundleShortVersionString") as? String ?? "Development" }
    static var channel: String? { value("WingsuitReleaseChannel") as? String }
    /// The commit's short hash, or nil.
    static var commit: String? { value("WingsuitCommit") as? String }
    /// The working copy had changes not yet committed when it was built.
    static var uncommitted: Bool { value("WingsuitUncommitted") as? Bool ?? false }
    static var builtAt: String? { value("WingsuitBuiltAt") as? String }

    static var subtitle: String {
        let build = (value("CFBundleVersion") as? String).map { "Build " + $0 }
        let details = [build, builtAt ?? channel].compactMap { $0 }
        return details.isEmpty ? "Local build" : details.joined(separator: " · ")
    }

    /// "Built from commit 1a2b3c4d5e6f on 2026-12-17 23:50", with a note when the copy had changes
    /// not yet committed.
    static var line: String {
        guard let commit else { return channel ?? "Built locally from source." }
        var line = "Built from commit \(commit)"
        if let builtAt { line += " on \(builtAt)" }
        if uncommitted { line += ", with changes not yet committed" }
        return line + "."
    }
}
