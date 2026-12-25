import AppKit

/// Wingsuit's own settings that the model may read and change when the owner asks ("switch to
/// the winged mic", "stop reading replies aloud"). Full-display observations include Settings.
/// Only the owner can change automatic listening, models, keys and permissions.
enum OwnSetting: String, CaseIterable {
    case composerStyle = "composer_style"
    case opensAt = "opens_at"
    case spokenReplies = "spoken_replies"
    /// Where the composer is now: moving it there keeps it there.
    case position = "position"

    /// Label used in the composer and History.
    var title: String {
        switch self {
        case .composerStyle: "Composer"
        case .opensAt: "Position"
        case .spokenReplies: "Spoken Replies"
        case .position: "Position"
        }
    }

    /// The values it takes, as the model gives them and is told them.
    var choices: [String] {
        switch self {
        case .composerStyle: ComposerStyle.allCases.map(\.choice)
        case .opensAt: ["center below the notch", "last position"]
        case .spokenReplies: ["on", "off"]
        case .position: CapsuleController.spots
        }
    }

    var guidance: String {
        choices.joined(separator: ", ") + (self == .position
            ? ", below the date, or a relative move such as down 16 points or up 1 cm" : "")
    }

    /// The choice a value names, whatever its case, spacing or underscores, or by a plain other
    /// word for it; nil when it names none.
    func choice(for value: String) -> String? {
        let plain = value.lowercased().replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if choices.contains(plain) { return plain }
        let otherWords: [String: String] = switch self {
        case .composerStyle: ["bar": "winged bar", "mic": "winged mic", "microphone": "winged mic", "winged microphone": "winged mic",
                              "wing notch": "notch", "wing notch style": "notch", "wing mic": "winged mic",
                              "winged composer": "winged bar", "winged composer style": "winged bar", "winged notch": "notch", "winged notch style": "notch", "notch style": "notch"]
        case .opensAt: ["center": "center below the notch", "centre": "center below the notch", "centered": "center below the notch",
                        "center below notch": "center below the notch", "centre below the notch": "center below the notch",
                        "below notch": "center below the notch", "below the notch": "center below the notch",
                        "below menu bar": "center below the notch", "below the menu bar": "center below the notch",
                        "remember last position": "last position", "where i left it": "last position", "last": "last position"]
        case .spokenReplies: ["true": "on", "yes": "on", "false": "off", "no": "off"]
        case .position: ["left": "top left", "right": "top right", "center": "top center", "centre": "top center",
                         "top": "top center", "bottom": "bottom center", "top centre": "top center",
                         "below notch": "top center", "below the notch": "top center", "under the notch": "top center",
                         "below menu bar": "top center", "below the menu bar": "top center",
                         "bottom centre": "bottom center", "center of the screen": "middle", "centre of the screen": "middle"]
        }
        return otherWords[plain]
    }
}

extension ComposerStyle {
    /// The style as the model names it ("winged mic").
    var choice: String { rawValue.lowercased() }
}

/// Reads and changes Wingsuit's own settings for the `wingsuit_settings` tool. A change goes
/// through the same code as Settings (`live`), is written in History, and the owner sees one line
/// saying what changed.
@MainActor
struct OwnSettings {
    /// A setting's value now, as one of its choices.
    var read: (OwnSetting) -> String
    /// Makes a change, given one of the setting's choices.
    var write: (OwnSetting, String) -> Void
    /// Shows the owner one line on the bar.
    var tell: (String) -> Void
    var move: ((ComposerMove) -> Bool)? = nil
    /// Opens the Settings window, at a page when one is named.
    var open: ((String?) -> Void)? = nil

    /// The tool call. With no setting, every setting and its value; with a setting alone, its
    /// value and choices; with a value too, the change. Returns what the model reads.
    func perform(setting: String?, value: String?, history: History?, practice: Bool) -> String {
        let names = OwnSetting.allCases.map(\.rawValue).joined(separator: ", ")
        let name = (setting ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            let each = OwnSetting.allCases.map { "\($0.rawValue) is \(read($0)) (\($0.guidance))" }
            return "Wingsuit's settings: " + each.joined(separator: "; ") + "."
        }
        // Opening Settings does not authorize changing any controls on an owner-only page.
        if name.lowercased() == "window", let open {
            guard !practice else { return "Practice: would open Settings." }
            open(value)
            history?.record(.note, "opened Settings for the owner")
            return "Changed what is showing: Settings is open. If visible, you may click and scroll, but never type. "
                + "Models, Voice, Chats and Permissions are read-only for you."
        }
        guard let which = OwnSetting(rawValue: name.lowercased().replacingOccurrences(of: " ", with: "_")) else {
            return "Not done: only \(names) are available. Ask the owner to change other options in Wingsuit's Settings."
        }
        let now = read(which)
        let wanted = (value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return "\(which.rawValue) is \(now) (choices: \(which.guidance))." }
        if which == .position, let change = ComposerMove(toolValue: wanted.lowercased()) {
            guard !practice else { return "Not done: Practice keeps settings unchanged." }
            guard move?(change) == true else {
                return "Not done: the composer could not move farther within this display."
            }
            history?.record(.note, "Moved the composer: \(wanted)")
            return "Changed position by moving the composer within the display bounds. Do not repeat the move."
        }
        guard let choice = which.choice(for: wanted) else {
            return "Not done: \(which.rawValue) takes \(which.guidance), not \(wanted)."
        }
        guard !practice else {
            return "Not done: Practice keeps settings unchanged. Tell the owner how to make the change in Settings."
        }
        // A position name describes a third of the display. Even in the top third,
        // a request to center should snap exactly to the camera axis.
        if choice == now, which != .position {
            if which == .opensAt, choice == "center below the notch" {
                write(which, choice)
                return "opens_at is already \(choice). Reapplied the opening position."
            }
            return "\(which.rawValue) is already \(choice); nothing changed."
        }
        // The line first: a change that says more about itself on the bar ("This screen has no
        // notch…") then replaces it.
        let label: String = switch which {
        case .opensAt: choice == "last position" ? "Last Position" : "Below Notch"
        case .composerStyle: ComposerStyle.allCases.first { $0.choice == choice }?.title ?? choice
        case .spokenReplies: choice.capitalized
        default: choice
        }
        tell("\(which.title): \(label).")
        write(which, choice)
        let after = read(which)
        guard after == choice else {
            history?.record(.problem, "setting not changed: \(which.title.lowercased()) stayed \(after), asked for \(choice)")
            tell("\(which.title) is still \(after).")
            return "Not done: \(which.rawValue) is still \(after). Tell the owner it can be changed in Wingsuit's Settings."
        }
        history?.record(.note, "setting changed by the model: \(which.title.lowercased()) \(now) -> \(choice)")
        return "Changed \(which.rawValue) from \(now) to \(choice). The owner sees a line saying so; no need to repeat it."
    }

    /// Whether a result of `perform` is a change made, or one already in place: the request may
    /// end with it. A read goes back to the model, which has not seen the value yet.
    nonisolated static func settles(_ result: String) -> Bool {
        result.hasPrefix("Changed ") || OwnSetting.allCases.contains { result.hasPrefix("\($0.rawValue) is already ") }
    }

    /// Verify the exact requested design in the same live setting the UI reads.
    /// A read, a different preference, or a value that didn't stick has no receipt.
    func verifiedComposer(_ arguments: ActionArguments) -> String? {
        guard arguments.setting == OwnSetting.composerStyle.rawValue, let requested = arguments.value,
              let expected = OwnSetting.composerStyle.choice(for: requested),
              read(.composerStyle) == expected else { return nil }
        return ComposerStyle.allCases.first { $0.choice == expected }?.title
    }

    /// Wingsuit's real settings: read from where Settings shows them, changed through the same
    /// handlers its controls call.
    static func live(_ settings: SettingsModel, composer: CapsuleController? = nil, tell: @escaping (String) -> Void) -> OwnSettings {
        OwnSettings(read: { setting in
            switch setting {
            case .composerStyle: ComposerStyle.current.choice
            case .opensAt: settings.centered ? "center below the notch" : "last position"
            case .spokenReplies: settings.speaker.enabled ? "on" : "off"
            case .position: composer?.spot ?? "top center"
            }
        }, write: { setting, choice in
            switch setting {
            case .composerStyle:
                if let style = ComposerStyle.allCases.first(where: { $0.choice == choice }) { settings.onStyle?(style) }
            case .opensAt: settings.onCenter?(choice == "center below the notch")
            case .spokenReplies: settings.speaker.enabled = choice == "on"
            case .position:
                // Moved by asking, it stays there: it opens where it was left from now on.
                if settings.centered { settings.onCenter?(false) }
                composer?.move(to: choice)
            }
        }, tell: tell, move: { settings.onMove?($0) ?? false })
    }
}
