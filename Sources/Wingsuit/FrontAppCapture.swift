import AppKit
import os

/// A single process on one display. Never infer an app from a name, the pointer or a window
/// behind Wingsuit. A new observation chooses its own target after the last action.
struct FrontAppTarget: Sendable {
    let pid: pid_t

    init(front: pid_t?, own: pid_t) throws {
        guard let front, front > 0, front != own else { throw ScreenEyes.Problem.noFrontApplication }
        pid = front
    }

    func includes(owner: pid_t?, onScreen: Bool, window: CGRect, display: CGRect) -> Bool {
        owner == pid && onScreen && !window.intersection(display).isEmpty
    }

    func verifyFilter(processes: [pid_t]) throws {
        guard processes == [pid] else { throw ScreenEyes.Problem.noFrontApplication }
    }

    func verifyFocus(front: pid_t?, changed: Bool) throws {
        guard !changed, front == pid else { throw ScreenEyes.Problem.noFrontApplication }
    }
}

/// Watch from before the display lookup until the last captured frame has been checked.
/// An intervening focus change invalidates the frame even when the original app is back in front.
@MainActor
final class FrontAppCapture {
    nonisolated let target: FrontAppTarget
    private let changed: OSAllocatedUnfairLock<Bool>
    private let observation: NSKeyValueObservation

    static func begin() async throws -> FrontAppCapture {
        let workspace = NSWorkspace.shared
        if workspace.frontmostApplication?.processIdentifier == getpid() {
            // Give the composer a moment to return the keyboard after a typed request.
            _ = await Executor.waitFor(until: Date().addingTimeInterval(Tuning.settleDuration),
                                       notifications: [NSWorkspace.didActivateApplicationNotification],
                                       center: workspace.notificationCenter) {
                NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid()
            }
        }
        try Task.checkCancellation()
        return try FrontAppCapture()
    }

    private init() throws {
        let flag = OSAllocatedUnfairLock(initialState: false)
        let workspace = NSWorkspace.shared
        changed = flag
        observation = workspace.observe(\.frontmostApplication, options: []) { _, _ in
            flag.withLock { $0 = true }
        }
        target = try FrontAppTarget(front: workspace.frontmostApplication?.processIdentifier, own: getpid())
    }

    func verify() throws {
        try target.verifyFocus(front: NSWorkspace.shared.frontmostApplication?.processIdentifier,
                               changed: changed.withLock { $0 })
    }
}
