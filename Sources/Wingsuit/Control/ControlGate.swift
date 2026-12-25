import AppKit

/// Whether the task loop in Control/ works the Mac. There is one loop; it is changed in place,
/// step by step, never replaced by a second one.
enum ControlEngine: Sendable, Equatable {
    case off, taskLoop
}

/// A prior opt-out or preview must never silently begin posting input.
enum ControlSetting: String, Sendable, CaseIterable {
    case off, practice, active
    var controlsMac: Bool { self == .active }
}

/// Decides whether a request is worked on the Mac or only answered in words. `submit` asks this,
/// and nothing else, before handing a request to the task loop.
@MainActor
enum ControlGate {
    /// The loop that is built and wired in.
    static let wired: ControlEngine = .taskLoop

    private static let settingKey = "controlSetting"

    /// macOS permissions are required for live actions. Unknown values remain non-posting.
    static func savedSetting(in defaults: UserDefaults) -> ControlSetting {
        guard let saved = defaults.object(forKey: settingKey) else { return .active }
        if let value = saved as? String, ["on", "ask", "yolo"].contains(value) { return .active }
        return (saved as? String).flatMap(ControlSetting.init(rawValue:)) ?? .practice
    }

    static var setting: ControlSetting {
        get { savedSetting(in: .standard) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: settingKey) }
    }

    /// A deliberate Off is different from missing permission. Practice never posts input.
    static func access(for mode: ControlSetting, screenAllowed: Bool, controlAllowed: Bool)
        -> (engine: ControlEngine, missingAccess: String?) {
        guard mode != .off else { return (.off, nil) }
        if mode.controlsMac && !controlAllowed {
            return (.off, screenAllowed ? "Allow Computer Control in Permissions."
                                        : "Allow Screen Recording and Computer Control in Permissions.")
        }
        guard screenAllowed else { return (.off, "Allow Screen Recording in Permissions.") }
        return (wired, nil)
    }

    /// Check only the permissions needed by this mode, without prompting or saving the result.
    static var access: (engine: ControlEngine, missingAccess: String?) {
        let mode = setting
        return access(for: mode, screenAllowed: mode != .off && ScreenEyes.isAllowed,
                      controlAllowed: mode.controlsMac && ControlAccess.isAllowed)
    }

    static var engine: ControlEngine { access.engine }
    static var missingAccess: String? { access.missingAccess }

    /// Whether the engine only rehearses: the cursor shows each action and nothing is posted.
    static var isPractice: Bool { setting == .practice }
}
