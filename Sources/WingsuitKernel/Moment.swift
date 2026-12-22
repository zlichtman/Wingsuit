// Shared by every lane; changed by none in the first stretch (Ground moved it here).
import Foundation

/// A point in time on the monotonic clock. Every time a step keeps (the picture taken, the
/// request sent, the first byte, the reply's end, the owner's input) is one of these, so the
/// wall clock changing never bends a wait or a cooldown.
package typealias Moment = ContinuousClock.Instant

extension Duration {
    /// The duration in seconds, as a Double.
    package var seconds: Double {
        let parts = components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }
}
