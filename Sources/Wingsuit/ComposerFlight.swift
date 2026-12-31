/// Keep the flying wings' geometry tied to the old style until the handoff at the Dock.
/// A second choice during either flight replaces only the destination.
struct ComposerFlight {
    enum Stage { case docked, rising, aloft, returning }
    enum Action { case stay, rise, queue, returnToDock }
    private(set) var displayed: ComposerStyle
    private(set) var requested: ComposerStyle

    init(_ style: ComposerStyle) {
        displayed = style
        requested = style
    }

    mutating func choose(_ style: ComposerStyle, during stage: Stage) -> Action {
        guard style != requested else { return .stay }
        requested = style
        switch stage {
        case .docked: return .rise
        case .rising, .returning: return .queue
        case .aloft: return displayed == requested ? .stay : .returnToDock
        }
    }

    mutating func departDock() -> ComposerStyle {
        displayed = requested
        return displayed
    }

    func needsReturn(onNotch: Bool, hasNotch: Bool) -> Bool {
        displayed != requested || onNotch != (requested == .notch && hasNotch)
    }
}
