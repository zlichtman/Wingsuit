import AppKit
import ApplicationServices
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func clickRetryRequiresOneUnchangedTargetAndFreshAppEvidence() throws {
        var seen = try ControlSelfTest.grey()
        let pid: pid_t = getpid() == 42 ? 43 : 42
        let other = pid + 1
        seen.observedAppPID = pid
        let frame = CGRect(x: 100, y: 300, width: 80, height: 32)
        let point = CGPoint(x: frame.midX, y: frame.midY)
        // Opaque equality tokens only. No AX queries, windows, or input events.
        let original = Executor.ControlIdentity(AXUIElementCreateApplication(getpid()))
        let changed = Executor.ControlIdentity(AXUIElementCreateSystemWide())
        let hit = Executor.Element(role: "AXButton", label: "Search", pid: pid, frame: frame,
                                   enabled: true, identity: original)
        func matches(_ first: Executor.Element?, _ fresh: Executor.Element?,
                     originalPID: pid_t?, front: pid_t?, window: pid_t?) -> Bool {
            Executor.retryMatches(first, originalPID: originalPID, fresh: fresh, at: point,
                                  seen: seen, front: front, window: window)
        }
        func stable(_ first: Executor.Element?, _ fresh: Executor.Element?) -> Bool {
            matches(first, fresh, originalPID: first?.pid, front: pid, window: pid)
        }
        #expect(stable(nil, hit))
        #expect(stable(hit, hit))
        var missingPID = hit
        missingPID.pid = 0
        #expect(stable(missingPID, hit))
        #expect(!stable(hit, nil))
        #expect(!stable(nil, nil))
        #expect(!matches(nil, hit, originalPID: other, front: pid, window: pid))
        #expect(!matches(nil, hit, originalPID: 0, front: pid, window: pid))
        #expect(!matches(hit, hit, originalPID: pid, front: other, window: pid))
        #expect(!matches(hit, hit, originalPID: pid, front: pid, window: other))
        #expect(!matches(hit, hit, originalPID: pid, front: pid, window: nil))
        var altered = hit
        altered.pid = other
        #expect(!stable(altered, hit))
        altered = hit
        altered.identity = changed
        #expect(!stable(hit, altered))
        altered.identity = nil
        #expect(!stable(nil, altered))
        altered = hit
        altered.frame = frame.offsetBy(dx: 100, dy: 0)
        #expect(!stable(nil, altered))
        altered = hit
        altered.protectedInput = true
        #expect(!stable(altered, hit))
        #expect(ConsequenceGate.decide(ConsequenceGate.click(altered)) == .block)
        altered = hit
        altered.enabled = false
        #expect(!stable(altered, hit))
        var checkbox = Executor.Element(role: "AXCheckBox", label: "Wrap", pid: pid, frame: frame,
                                        enabled: true, identity: original, toggleState: .off)
        let unchecked = checkbox
        #expect(stable(unchecked, checkbox))
        checkbox.toggleState = .on
        #expect(!stable(unchecked, checkbox))
        seen.capturedFrontPID = other
        #expect(!stable(hit, hit))
        seen.capturedFrontPID = nil
        seen.observedAppPID = nil
        #expect(!stable(nil, hit))
    }

    @Test func unidentifiedClickDoesNotClaimAPermissionDenialOrInviteAnOverride() async {
        let executor = Executor()
        var decisions: [ConsequenceGate.Decision] = []
        executor.onGateDecision = { input, outcome in
            #expect(input.action == .click && input.evidence == .changed)
            decisions.append(outcome)
        }
        executor.needsPermission = { _, _ in Issue.record("No app was identified for a permission request.") }
        executor.approve = { _ in Issue.record("A confirmation cannot identify a missing app."); return .approved }
        let message = await executor.unidentifiedApp(for: .click)
        #expect(message.contains("could not identify the target app"))
        #expect(!message.localizedCaseInsensitiveContains("permission"))
        #expect(executor.blockedApp == nil && decisions == [.block])
    }
}
