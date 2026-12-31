import AppKit
import Carbon

/// Register only the chosen chord with macOS. No listener for unrelated keystrokes.
enum ComposerShortcut: String, CaseIterable {
    case none = "None"
    case optionSpace = "⌥ Space"
    case controlSpace = "⌃ Space"
    case shiftCommandSpace = "⇧⌘ Space"
    case controlOptionSpace = "⌃⌥ Space"

    static let key = "composerShortcut"
    var modifiers: UInt32? {
        switch self {
        case .none: nil
        case .optionSpace: UInt32(optionKey)
        case .controlSpace: UInt32(controlKey)
        case .shiftCommandSpace: UInt32(shiftKey | cmdKey)
        case .controlOptionSpace: UInt32(controlKey | optionKey)
        }
    }
}

/// Lifetime is the application delegate's. Register a replacement before releasing
/// the existing shortcut so a conflict never takes away the working shortcut.
@MainActor
final class ComposerHotKey {
    private var registration: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var current: ComposerShortcut = .none
    private static let signature: OSType = 0x57696E67
    static let shared = ComposerHotKey()
    var onPress: (() -> Void)?

    func install(_ shortcut: ComposerShortcut) -> Bool {
        guard shortcut != current else { return true }
        var replacement: EventHotKeyRef?
        if let modifiers = shortcut.modifiers {
            if handler == nil {
                var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
                let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
                    guard let event else { return OSStatus(eventNotHandledErr) }
                    var token = EventHotKeyID()
                    let status = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                        EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &token)
                    guard status == noErr, token.signature == 0x57696E67 else { return OSStatus(eventNotHandledErr) }
                    MainActor.assumeIsolated { ComposerHotKey.shared.onPress?() }
                    return noErr
                }, 1, &event, nil, &handler)
                guard status == noErr else { return false }
            }
            let token = EventHotKeyID(signature: Self.signature, id: modifiers)
            guard RegisterEventHotKey(UInt32(kVK_Space), modifiers, token, GetApplicationEventTarget(), 0, &replacement) == noErr,
                  replacement != nil else { return false }
        }
        if let registration { UnregisterEventHotKey(registration) }
        registration = replacement
        current = shortcut
        return true
    }
}

/// Fastest overlaps pointer travel with checks. Slower options let the owner
/// follow the cursor before the executor revalidates the target and clicks.
enum PointerPace: String, CaseIterable {
    case fastest = "Fastest", fast = "Fast", relaxed = "Steady"
    static let key = "pointerPace"
    static func saved(in defaults: UserDefaults = .standard) -> Self {
        defaults.string(forKey: key).flatMap(Self.init(rawValue:)) ?? .fastest
    }

    func duration(distance: CGFloat) -> Double {
        let travel = min(max(0.06 + Double(distance) / 9000, 0.08), 0.22)
        switch self {
        case .fastest: return travel * 0.6
        case .fast: return travel
        case .relaxed: return travel * 2
        }
    }
}
