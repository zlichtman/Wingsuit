import AppKit
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    /// A private notification center and synthetic PIDs. No Dock click, window or app.
    @Test func dockLaunchWaitsForMatchingFocusAndWindow() async {
        let center = NotificationCenter()
        var pid: pid_t?
        var checked: [pid_t] = []
        let arrival = Task { @MainActor in
            await Executor.waitForLaunch(center: center, interrupted: { false }, target: { pid }) { candidate in
                checked.append(candidate)
                return true
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
        center.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        try? await Task.sleep(for: .milliseconds(30))
        #expect(checked.isEmpty)
        pid = 42
        center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
        let result = await arrival.value
        #expect(result?.pid == 42 && result?.window == true && checked == [42])
        #expect(Tuning.appFrontWait > 3 && Tuning.appColdWindowWait > Tuning.appWindowWait)
    }

    @Test func dockLaunchRejectsLostFocusAndOwnerTakeover() async {
        let center = NotificationCenter()
        var pid: pid_t = 42
        let switched = await Executor.waitForLaunch(center: center, interrupted: { false }, target: { pid }) { _ in
            pid = 43
            return true
        }
        #expect(switched == nil)
        let interrupted = await Executor.waitForLaunch(center: center, interrupted: { true }, target: { 42 }) { _ in
            Issue.record("Owner input should end the wait before checking the window")
            return true
        }
        #expect(interrupted == nil)
        let hidden = await Executor.waitForLaunch(center: center, interrupted: { false }, target: { 42 }) { _ in false }
        #expect(hidden?.window == false)
        #expect(Executor.actionStatus(Executor.pendingLaunch, preview: false) == "unconfirmed")
        #expect(StepReport.state(of: Executor.pendingLaunch, interrupted: false) == .notDone)
    }
}
