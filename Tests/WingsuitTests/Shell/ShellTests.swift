import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks {
    /// Settings and approvals by voice.
    @Suite @MainActor struct ShellChecks {
        init() { _ = NSApplication.shared }

        @Test func settings() { ControlSelfTest.checkSettings() }

        @Test func voiceApproval() async { await VoiceApprovalChecks.run() }
    }
}
