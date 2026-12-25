import AppKit
import ApplicationServices
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func driverChecksTheOriginalControlThroughPosting() throws {
        var seen = try ControlSelfTest.grey()
        seen.observedAppPID = 42
        let frame = CGRect(x: 100, y: 400, width: 90, height: 24)
        let center = try #require(seen.pixel(CGPoint(x: frame.midX, y: frame.midY)))
        // Opaque references only. No queries, event posting or app activation.
        let original = Executor.ControlIdentity(AXUIElementCreateApplication(getpid()))
        let replacement = Executor.ControlIdentity(AXUIElementCreateSystemWide())
        let mark = Executor.Mark(role: "button", label: "Today", center: center, identity: original)
        let target = Executor.DriverTarget(mark: mark, pid: 42)
        let hit = Executor.Element(role: "AXButton", label: "Today", pid: 42,
                                   frame: frame, enabled: true, identity: original)
        #expect(target.matches(hit, in: seen))
        #expect(!target.matches(nil, in: seen))
        let otherRole = Executor.Element(role: "AXLink", label: "Today", pid: 42,
                                         frame: frame, enabled: true, identity: original)
        let otherLabel = Executor.Element(role: "AXButton", label: "Month", pid: 42,
                                          frame: frame, enabled: true, identity: original)
        #expect(!target.matches(otherRole, in: seen))
        #expect(!target.matches(otherLabel, in: seen))
        var changed = hit
        changed.identity = replacement
        #expect(!target.matches(changed, in: seen))
        changed = hit
        changed.pid = 43
        #expect(!target.matches(changed, in: seen))
        changed = hit
        changed.frame = frame.offsetBy(dx: 5, dy: 0)
        #expect(!target.matches(changed, in: seen))
        changed.frame = nil
        #expect(!target.matches(changed, in: seen))
        changed = hit
        changed.enabled = false
        #expect(!target.matches(changed, in: seen))
        changed.enabled = nil
        #expect(!target.matches(changed, in: seen))
        seen.observedAppPID = 43
        #expect(!target.matches(hit, in: seen))
        seen.observedAppPID = nil
        #expect(!target.matches(hit, in: seen))
    }

    @Test func onlySingleNavigationClicksCanCarryDriverEvidence() {
        let mark = Executor.Mark(role: "button", label: "Today", center: CGPoint(x: 10, y: 20))
        let target = Executor.DriverTarget(mark: mark, pid: 42)
        let exact = ActionArguments(x: 10, y: 20)
        #expect(target.accepts("click", arguments: exact))
        #expect(!target.accepts("drag", arguments: exact))
        #expect(!target.accepts("click", arguments: .init(x: 11, y: 20)))
        #expect(!target.accepts("click", arguments: .init(x: 10, y: 20, button: "right")))
        #expect(!target.accepts("click", arguments: .init(x: 10, y: 20, clicks: 2)))
        #expect(!target.accepts("click", arguments: .init(x: 10, y: 20, next_control: "Month")))
        for (role, name) in Executor.Element.navigationRoles {
            #expect(Executor.Element(role: role, label: "Today", pid: 42, enabled: true).navigationRole == name)
            for label in ["Send", "Delete", "Pay now", "Confirm", "Share", "", " Today", "To\nday", String(repeating: "A", count: 40)] {
                #expect(Executor.Element(role: role, label: label, pid: 42, enabled: true).navigationRole == nil)
            }
        }
        #expect(Executor.Element(role: "AXStaticText", label: "Today", pid: 42, enabled: true).navigationRole == nil)
    }

    @Test func practiceAndRejectedCallsNeverArmNavigationHints() async throws {
        let seen = try ControlSelfTest.grey()
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        let mark = Executor.Mark(role: "button", label: "Today", center: CGPoint(x: 10, y: 20))
        let target = Executor.DriverTarget(mark: mark, pid: 42)
        let call = ToolCall(id: "one", name: "click", arguments: Data(#"{"x":10,"y":20}"#.utf8))
        let practice = await executor.perform(call, seen: seen)
        #expect(practice.hasPrefix("Would click"))
        #expect(executor.lastNavigationLabel == nil && executor.lastNavigationPID == nil)
        let missing = await executor.perform(call, seen: seen, requiring: target)
        #expect(missing.hasPrefix("Not done:"))
        #expect(executor.lastNavigationLabel == nil && executor.lastNavigationPID == nil)
    }
}
