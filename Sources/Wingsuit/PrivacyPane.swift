import AppKit

/// System Settings keeps its Accessibility privacy anchor even on Macs where
/// Apple now calls this page System & App Protection Override.
enum PrivacyPane: String, CaseIterable {
    case screen = "Privacy_ScreenCapture"
    case microphone = "Privacy_Microphone"
    case camera = "Privacy_Camera"
    case control = "Privacy_Accessibility"

    var title: String {
        switch self {
        case .screen: "Screen Recording"
        case .microphone: "Microphone"
        case .camera: "Camera"
        case .control: "Computer Control"
        }
    }

    var systemTitle: String {
        switch self {
        case .screen: return "Screen & System Audio Recording"
        case .microphone: return "Microphone"
        case .camera: return "Camera"
        case .control:
            if #available(macOS 27.3, *) { return "System & App Protection Override" }
            return "Accessibility"
        }
    }

    var directions: String { "System Settings → Privacy & Security → \(systemTitle)" }

    /// Both routes identify the specific page. Never replace it with the privacy overview
    /// on a timer, even if the user has not granted access yet.
    @MainActor
    func open(using launch: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> String? {
        for pane in ["com.apple.settings.PrivacySecurity.extension", "com.apple.preference.security"] {
            if let url = URL(string: "x-apple.systempreferences:\(pane)?\(rawValue)"), launch(url) { return nil }
        }
        return directions
    }
}
