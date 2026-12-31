import AppKit

/// Local movements of Wingsuit's panel in AppKit coordinates.
enum ComposerMove: Equatable {
    case belowDate
    case nudge(direction: Direction, amount: Amount)

    enum Direction: String { case up, down, left, right }
    enum Amount: Equatable {
        case points(Double), centimeters(Double), pixels(Double)

        @MainActor
        func distance(_ direction: Direction, on screen: NSScreen) -> CGFloat? {
            distance(direction, display: screen.frame.size, millimeters: CGDisplayScreenSize(screen.displayID),
                     backingScale: screen.backingScaleFactor)
        }

        func distance(_ direction: Direction, display: CGSize, millimeters: CGSize, backingScale: CGFloat) -> CGFloat? {
            let points: CGFloat
            switch self {
            case .points(let value):
                points = CGFloat(value)
            case .pixels(let value):
                points = CGFloat(value) / (backingScale.isFinite && backingScale > 0 ? backingScale : 1)
            case .centimeters(let value):
                // The logical frame already reflects the selected display scaling. Match axes
                // when a rotated display reports its physical size in its native orientation.
                let horizontal = direction == .left || direction == .right
                let span = horizontal ? display.width : display.height
                let rotated = (display.width > display.height) != (millimeters.width > millimeters.height)
                let mm = horizontal != rotated ? millimeters.width : millimeters.height
                // Virtual displays may not report physical dimensions. Approximate at 72 pt/in.
                let measured = mm.isFinite && mm > 0 && span.isFinite && span > 0
                points = CGFloat(value) * (measured ? 10 * span / mm : 72 / 2.54)
            }
            return points.isFinite && points > 0 ? points : nil
        }
    }
}
