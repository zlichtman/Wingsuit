import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var plannerForHandoff: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
    }

    @Test func helperOnlyTakesGroundedNavigation() throws {
        let create = Executor.Mark(role: "button", label: "New Message", center: CGPoint(x: 182, y: 82))
        let send = Executor.Mark(role: "button", label: "Send", center: CGPoint(x: 20, y: 20))
        let search = Executor.Mark(role: "text field", label: "Search", center: CGPoint(x: 60, y: 20))
        func helper(_ next: String, _ marks: [Executor.Mark]) -> LocalDriver? {
            LocalDriver(planner: plannerForHandoff, model: "fast", request: "Draft an email to Jamie about lunch.",
                        pointing: false, marks: marks, nextControl: next)
        }
        let driver = try #require(helper("New Message", [create, send]))
        #expect(helper("New Message", [create, create]) == nil)
        #expect(helper("New Message", [send]) == nil)
        #expect(helper("New Message then Send", [create, send]) == nil)
        #expect(helper("Send", [send]) == nil)
        #expect(helper("Search", [search]) == nil)
        let body = try #require(try driver.client.stepRequest(system: driver.prompt, turns: driver.turns,
                                                               webSearch: false, maxTokens: nil).httpBody)
        let wire = String(decoding: body, as: UTF8.self)
        #expect(wire.contains("New Message") && wire.contains("Jamie") && wire.contains("182,82"))
        #expect(!wire.contains("next_control") && !wire.contains("image_url") && !wire.contains("type_text"))
        #expect(!wire.contains("Search") && !wire.contains("Send"))
        let receipt = ToolResult(id: "one", name: "click", text: "Clicked “New Message”.")
        #expect(driver.next(after: receipt, changed: true, interrupted: false, ownerChanged: false,
                            marks: [send], verifiedFront: true) == nil)
        let chain = try #require(LocalDriver(planner: plannerForHandoff, model: "fast",
            request: "Open Calendar then click Today", pointing: false,
            marks: [.init(role: "button", label: "Today", center: CGPoint(x: 10, y: 34))]))
        #expect(chain.compactRequest)
        for request in ["Is Calendar open?", "Open Calendar if a file exists", "Find my Calendar file", "Do not open Calendar"] {
            let pilot = try #require(LocalDriver(planner: plannerForHandoff, model: "fast", request: request,
                                                  pointing: false, marks: []))
            #expect(!pilot.compactRequest)
        }
    }

    @Test func answerAndUncertainEditSurviveUnrelatedActions() {
        var progress = TaskProgress("Draft the message")
        progress.clarify(question: "Which person?", answer: "Jamie Rivera")
        #expect(progress.previousAnswer(to: "which person?") == "Jamie Rivera")
        #expect(progress.stepState.contains("Jamie Rivera"))
        let field = AXUIElementCreateApplication(getpid())
        let other = AXUIElementCreateSystemWide()
        let call = ToolCall(id: "1", name: "type_text", arguments: Data(#"{"text":"hello"}"#.utf8))
        let failed = ToolResult(id: "1", name: "type_text", text: "Unverified: caret moved.")
        let written = ToolResult(id: "1", name: "type_text", text: "Verified: exact edit.")
        progress.record([failed], action: call, changed: true, target: field)
        progress.redirect(["And open another window"])
        #expect(progress.previousAnswer(to: "Which person?") == nil)
        progress.record([written], action: call, changed: true, target: other)
        #expect(progress.editFailure(result: "field_edit") != nil && progress.refusal(for: call) != nil)
        progress.record([written], action: call, changed: true, target: field)
        #expect(progress.editFailure(result: "field_edit") == nil && progress.refusal(for: call) == nil)
    }

    @Test func pausedSpeechDoesNotAuthorizeOrHang() async throws {
        let screen = try #require(NSScreen.screens.first)
        let f = ControlSelfTest.fixture(historyFile: Project.scratch("speech").appending(path: "history.md"))
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        var pausedID: UUID?
        runner.onPausedDuringSpeech = { pausedID = $0 }
        runner.ownerSpeaking = { true }
        runner.speechTimeout = .milliseconds(5)
        runner.nextStep = { _, _, _, _, _ in
            let tool = ToolCall(id: "t", name: "type_text", arguments: Data(#"{"text":"Old text"}"#.utf8))
            return AsyncThrowingStream { stream in
                stream.yield(.callClosed(tool))
                stream.yield(.finished(AgentReply(text: "", calls: [tool], anthropicContent: nil)))
                stream.finish()
            }
        }
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Write the text", choice: plannerForHandoff, key: nil, screen: screen)
        }
        #expect(problem?.contains("correction") == true && pausedID != nil)
        #expect(!runner.isRunning && runner.stepLog.read().isEmpty)
    }

}

extension AllChecks.ControlChecks {
    @Test func speechProgressKeepsLongDictationInOneTask() async throws {
        let screen = try #require(NSScreen.screens.first)
        let f = ControlSelfTest.fixture(historyFile: Project.scratch("dictation").appending(path: "history.md"))
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        var ticks: UInt64 = 0
        runner.ownerSpeaking = { ticks < 5 }
        runner.ownerSpeechProgress = { ticks += 1; return ticks }
        runner.speechTimeout = .milliseconds(5)
        var calls = 0
        runner.nextStep = { _, _, _, _, _ in
            calls += 1
            #expect(ticks >= 5)
            return AsyncThrowingStream { stream in
                stream.yield(.finished(AgentReply(text: "The document is blank.", calls: [], anthropicContent: nil)))
                stream.finish()
            }
        }
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Describe the document", choice: plannerForHandoff, key: nil, screen: screen)
        }
        #expect(problem == nil && calls == 1 && !runner.isRunning)
    }
}
