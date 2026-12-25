import AppKit
@testable import Wingsuit

/// Simulate the interval before the offline rules compile. No test loads WebKit content
/// or orders a window on screen.
@MainActor
enum CanvasChecks {
    static func run(_ check: (String, Bool) -> Void) async {
        var failRules: (() -> Void)?
        let canvas = Canvas { complete in failRules = { complete(nil) } }
        guard let bounds = NSScreen.screens.first?.visibleFrame else {
            check("a display is available to check canvas placement", false)
            return
        }
        let frame = CGRect(x: bounds.midX - 80, y: bounds.midY - 50, width: 160, height: 100)
        let outside = await canvas.show(html: "Test", in: CGRect(x: 0, y: 0, width: 1, height: 1))
        check("a drawing too small for its close button is refused", outside.id == nil)
        let interrupted = await canvas.show(html: "Test", in: frame, isCurrent: { false })
        check("an interrupted request cannot show a drawing", interrupted.id == nil)

        // Make sure the first call is suspended inside the wait before replacing it.
        var started = false
        let old = Task { @MainActor in
            await canvas.show(html: "First", in: frame, id: "same") {
                started = true
                return true
            }
        }
        let deadline = ContinuousClock.now + .seconds(1)
        while !started && ContinuousClock.now < deadline { await Task.yield() }
        guard started else {
            old.cancel()
            check("first drawing reached the offline rule wait", false)
            return
        }
        let next = Task { @MainActor in await canvas.show(html: "Second", in: frame, id: "same") }
        let replaced = await old.value
        check("a superseded write cannot claim a note was shown",
              replaced.id == nil && replaced.message.contains("superseded"))
        canvas.clear("same")
        let dismissed = await next.value
        check("dismissal invalidates the newest pending write",
              dismissed.id == nil && dismissed.message.contains("dismissed"))
        failRules?()
        let failed = await canvas.show(html: "Test", in: frame)
        check("offline rule failure cannot report success", failed.id == nil && failed.message.contains("offline"))
        canvas.dryRun = true
        let practice = await canvas.show(html: "Test", in: frame)
        check("practice distinguishes rehearsal from presentation",
              practice.id != nil && practice.message.contains("Practice") && canvas.isEmpty)
    }
}
