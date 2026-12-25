import Foundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func actionAuditKeepsGoalsSeparateFromOutcomes() {
        let task = TaskRecord("Pause the track")
        let call = ToolCall(id: "one", name: "press_keys", arguments: Data(#"{"item":1,"keys":"space","effect":"pause"}"#.utf8))
        #expect(TaskRunner.actionPurpose(call, task: task) == "Part 1 · Pause playback")
        let skip = ToolCall(id: "skip", name: "click", arguments: Data(#"{"x":12,"y":34,"item":1,"intent":"next_track","effect":"play"}"#.utf8))
        #expect(TaskRunner.actionPurpose(skip, task: task) == "Part 1 · Next track")
        let dock = ToolCall(id: "dock", name: "open_app", arguments: Data(#"{"name":"Fixture"}"#.utf8))
        let posted = ToolResult(id: dock.id, name: dock.name, text: Executor.pendingLaunch + " Private data")
        #expect(TaskRunner.toolActivity(dock, result: posted, interrupted: false, marks: []) == "Dock clicked · App not confirmed in front")
        let bad = ToolCall(id: "bad", name: "click", arguments: Data(#"{"x":0,"y":0,"intent":"private text"}"#.utf8))
        #expect(TaskRunner.actionPurpose(bad, task: task) == nil)
        #expect(Executor.publicShortcut("private") == nil)
        #expect(Executor.publicShortcut("cmd+private") == nil)
        #expect(Executor.publicShortcut("space") == "space")
        let result = ToolResult(id: call.id, name: call.name, text: Executor.reviewInterrupted)
        #expect(Executor.actionStatus(result.text, preview: false) == "withdrawn")
        #expect(TaskRunner.toolActivity(call, result: result, interrupted: true, marks: []).contains("withdrawn"))
        var progress = TaskProgress(task.original)
        progress.record([result], action: call, changed: false)
        #expect(progress.task.parts.first?.lastTool == nil)
    }

    @Test func actionAuditSeparatesCleanupProposalFromVerifiedEffect() {
        let call = ToolCall(id: "close", name: "press_keys", arguments: Data(#"{"intent":"restore_workspace","keys":"cmd+w"}"#.utf8))
        func detail(_ text: String) -> String {
            let receipt = ToolResult(id: call.id, name: call.name, text: text)
            return TaskRunner.toolActivity(call, result: receipt, interrupted: false, marks: [])
        }
        #expect(detail("Not run: Finish part 3 or record its blocker before moving on.").contains("earlier task part"))
        #expect(detail("Not run: one action at a time. Look at the new screenshot first.").contains("fresh view"))
        #expect(detail("Not run: The owner's input changed. Read it and decide again.") == "Skipped · New owner input")
        #expect(detail("Not done: cleanup is off. Leave the workspace open.").contains("Cleanup is off"))
        #expect(detail("Not done: no verified temporary tab or window. Leave the workspace open.").contains("No verified task"))
        for receipt in [TaskWorkspace.Receipt.tab, .window, .hidden] {
            #expect(detail("Verified: " + receipt.rawValue) == receipt.rawValue)
            #expect(detail("Not done: " + receipt.rawValue) != receipt.rawValue)
        }
        for receipt in [TaskWorkspace.Receipt.input, .edited, .unverified] {
            #expect(detail("Not done: " + receipt.rawValue) == receipt.rawValue)
        }
    }

    @Test func actionAuditExplainsWaitsAndCapturesWithoutPrivateContents() {
        func detail(_ name: String, _ text: String, arguments: String = "{}") -> String {
            let call = ToolCall(id: "test", name: name, arguments: Data(arguments.utf8))
            let receipt = ToolResult(id: call.id, name: name, text: text)
            return TaskRunner.toolActivity(call, result: receipt, interrupted: false, marks: [])
        }
        #expect(detail("wait_until", ScreenWait.Result.timeout.rawValue) == "Wait timed out")
        #expect(detail("wait_until", ScreenWait.Result.quiet.rawValue) == "Screen settled")
        #expect(detail("wait_until", ScreenWait.Result.interrupted.rawValue).contains("Interrupted"))
        #expect(detail("look_camera", "Not done: camera request interrupted. No photo was taken.").contains("Interrupted"))
        #expect(detail("look_camera", "Not done: could not confirm a camera observation.").contains("confirm"))
        #expect(detail("look_camera", "Camera observation. Private contents") == "Analyzed one camera image")
        #expect(detail("save_screenshot", "Verified: saved Desktop/private.png", arguments: #"{"value":"notes"}"#) == "Saved the visible notes")
        #expect(!detail("update_task", "Part 1 is done. Private contents").contains("Private"))
        #expect(!detail("update_task", "Classified event Private. Recorded 2 ordered parts.").contains("Private"))
        let plan = "Classified event 2 as add. Recheck open work. Recorded 4 ordered parts."
        #expect(detail("update_task", plan) == plan)
    }

    @Test func actionAuditReviewShowsAppAndRoleWithoutDisclosingLabels() {
        let hit = Executor.Element(role: "AXButton", label: "Delete Private event", enabled: true)
        let request = ConsequenceGate.click(hit, effect: "navigation")
        let line = Executor.reviewLine(request, appName: "Test Calendar", role: hit.role, observed: hit.gateTarget)
        #expect(line == "Test Calendar · Button · Click · May delete")
        let warned = ConsequenceGate.click(nil, effect: "delete")
        let invalid = Executor.reviewLine(warned, appName: "/Private/path", role: "AXPrivate", observed: .unknown)
        #expect(invalid == "Click · May delete · Model warning")
        let call = ToolCall(id: "click", name: "click", arguments: Data(#"{"x":20,"y":20}"#.utf8))
        let mark = Executor.Mark(role: "button", label: hit.label, center: CGPoint(x: 20, y: 20))
        let posted = ToolResult(id: call.id, name: call.name, text: "Clicked Private event.")
        #expect(TaskRunner.toolActivity(call, result: posted, interrupted: false, marks: [mark]) == "Input posted · Button")
        let stale = ToolResult(id: call.id, name: call.name, text: "Not done: the screen changed while the owner was deciding.")
        #expect(TaskRunner.toolActivity(call, result: stale, interrupted: false, marks: [mark]) == "Skipped · Target changed during review")
    }

    @Test func actionAuditRecordsOnlyLiveReviewsAndBlocksPermanentDelete() async throws {
        let folder = Project.scratch("gate-audit")
        defer { try? FileManager.default.removeItem(at: folder) }
        let fixture = ControlSelfTest.fixture(historyFile: folder.appending(path: "history.md"))
        let history = fixture.history, executor = fixture.executor
        let runner = TaskRunner(executor: executor, canvas: fixture.canvas, history: history)
        defer { withExtendedLifetime(runner) {} }
        var asked = 0
        executor.approve = { _ in asked += 1; return .approved }
        let before = Executor.lastPostedAt
        history.begin("Fixture", model: "Local")
        let input = ConsequenceGate.click(.init(role: "AXButton", label: "Delete Private event"))
        _ = await executor.gate(input, role: "AXButton", stillSame: { true })
        #expect(!history.sections().flatMap(\.entries).contains { $0.kind == "review" })
        executor.dryRun = false
        let question = Approval(question: "Delete Private event?", verb: "Delete", kind: .deleting)
        let stale = await executor.gate(input, question: question, role: "AXButton", stillSame: { false })
        #expect(stale != nil)
        let permanent = ConsequenceGate.click(.init(role: "AXButton", label: "Delete permanently"))
        let blocked = await executor.gate(permanent, question: question, role: "AXButton", stillSame: { true })
        #expect(blocked == Executor.permanentDeletionBlocked)
        #expect(asked == 2 && Executor.lastPostedAt == before)
        let lines = history.sections().flatMap(\.entries).filter { $0.kind == "review" }.map(\.text)
        #expect(lines == ["Button · Click · May delete"])
        let seen = try ControlSelfTest.grey()
        executor.dryRun = true
        let call = ToolCall(id: "block", name: "click", arguments: Data(#"{"x":20,"y":20,"effect":"permanent_deletion"}"#.utf8))
        let receipt = ToolResult(id: call.id, name: call.name, text: await executor.perform(call, seen: seen))
        #expect(TaskRunner.toolActivity(call, result: receipt, interrupted: false, marks: []) == "Skipped · Permanent deletion requires the owner")
        #expect(asked == 2 && Executor.lastPostedAt == before)
    }

    @Test func actionAuditWaitCannotVerifyUncertainPlayback() {
        var task = TaskRecord("Pause the track")
        task.observe(item: 1, action: "press_keys", receipt: "Unverified: playback state")
        for action in ["wait", "wait_until"] {
            task.observe(item: 1, action: action, receipt: "Waited.")
            task.sawScreen()
            #expect(task.parts.first?.lastTool == "press_keys")
            #expect(task.parts.first?.verified == false)
        }
    }

    @Test func gateRetainsPositiveEvidenceWithoutAccessibleControls() {
        typealias Gate = ConsequenceGate
        let unknown = Gate.shortcut("space", flags: [])
        #expect(Gate.decide(Gate.keyEffect(unknown, effect: "send")) == .ask)
        #expect(Gate.decide(Gate.keyEffect(unknown, effect: "purchase")) == .block)
        let delete = Gate.shortcut("delete", flags: [])
        #expect(Gate.decide(Gate.keyEffect(delete, effect: "navigation")) == .ask)
        var context = Executor.FocusContext()
        context.activation = .unknown
        context.inCompose = true
        #expect(Gate.decide(Gate.enter(context, terminal: false, messaging: false)) == .ask)
    }
}
