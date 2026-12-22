import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private func correctionRunner() -> TaskRunner {
        let log = Project.scratch("planner").appending(path: "history.md")
        let f = ControlSelfTest.fixture(historyFile: log)
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.driverModel = { _ in nil }
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        return runner
    }

    private func runCorrection(_ runner: TaskRunner, on screen: NSScreen) async -> String? {
        let choice = ModelChoice(provider: .anthropic, baseURL: "http://127.0.0.1",
                                 model: "claude-opus-5-5", source: "fixture")
        return await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run("Find the folder", choice: choice, key: nil, screen: screen)
        }
    }

    private func completedCorrection(_ tool: ToolCall, signed: Data? = nil, withAnswer: Bool = false) -> AsyncThrowingStream<StepEvent, Error> {
        AsyncThrowingStream { stream in
            var calls: [ToolCall] = []
            func update(_ json: String) {
                calls.append(ToolCall(id: "update-\(calls.count)", name: "update_task", arguments: Data(json.utf8)))
            }
            if tool.name == "done" {
                update(#"{"operation":"add","event":1}"#)
                if withAnswer { update(#"{"operation":"answer","event":2,"item":1}"#) }
                update(#"{"operation":"done","item":1,"evidence":"Folder found in new view"}"#)
                update(#"{"operation":"done","item":2,"evidence":"Highlight checked"}"#)
            }
            calls.append(tool)
            for call in calls { stream.yield(.callClosed(call)) }
            stream.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: signed)))
            stream.finish()
        }
    }

    private var correctionDone: ToolCall {
        ToolCall(id: "complete", name: "done", arguments: Data(
            #"{"message":"Folder found and highlighted."}"#.utf8))
    }

    @Test func ownerUpdateCancelsPendingPlannerAndKeepsSignedHistory() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = correctionRunner()
        let standIn = try ControlSelfTest.grey()
        var looks = 0
        runner.observe = { _, _ in
            looks += 1
            return Sighting(displayID: standIn.displayID, frame: standIn.frame, scale: standIn.scale,
                            image: standIn.image, jpeg: Data("frame-\(looks)".utf8), capturedAt: .now)
        }
        let cue = Pointing(word: "there", time: 1, point: standIn.appKitPoint(CGPoint(x: 92, y: 76)),
                           target: "over the fixture folder")
        let previous = ToolCall(id: "a", name: "wait", arguments: Data(#"{"seconds":0}"#.utf8))
        let signed = Data(#"[{"type":"thinking","thinking":"fixture","signature":"signed"},{"type":"tool_use","id":"a","name":"wait","input":{"seconds":0}}]"#.utf8)
        let stale = ToolCall(id: "stale", name: "ask_owner",
                             arguments: Data(#"{"missing":"target","question":"Outdated question?"}"#.utf8))
        runner.ask = { _ in Issue.record("A superseded proposal ran"); return nil }
        var round = 0
        var prior: [Data] = []
        var final: [AgentTurn] = []
        var goal = ""
        let stalled = AsyncThrowingStream<StepEvent, Error>.makeStream()
        var deadline: Task<Void, Never>?
        defer { deadline?.cancel(); stalled.continuation.finish() }
        func wire(_ turns: [AgentTurn]) throws -> [Data] {
            try ModelClient.anthropicMessages(turns, model: "claude-opus-5-5").map {
                try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])
            }
        }
        runner.nextStep = { [weak runner] _, _, turns, _, currentGoal in
            round += 1
            if round == 1 { return completedCorrection(previous, signed: signed) }
            if round == 2 {
                prior = (try? wire(turns)) ?? []
                stalled.continuation.yield(.firstByte)
                stalled.continuation.yield(.callArguments(name: "ask_owner", json: "{"))
                // Run after nextStep returns, during the stream wait. Without
                // cancellation this request would hang indefinitely.
                deadline = Task { @MainActor [weak runner] in
                    await Task.yield()
                    _ = runner?.add(ownerWords: "Highlight it there", pointing: [cue])
                    stalled.continuation.yield(.callClosed(stale))
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                    stalled.continuation.finish(throwing: StepProblem.cutOff)
                }
                return stalled.stream
            }
            final = turns
            goal = currentGoal
            return completedCorrection(correctionDone)
        }
        let problem = await runCorrection(runner, on: screen)
        #expect(problem == nil && round == 3 && looks == 3)
        #expect(prior.count == 3 && final.count == 4)
        let resumed = try wire(final)
        #expect(Array(resumed.prefix(prior.count)) == prior)
        guard case .request(let update, let image) = final.last else {
            Issue.record("Expected a fresh owner request"); return
        }
        #expect(goal.contains("Highlight it there") && update.components(separatedBy: "Highlight it there").count == 2)
        #expect(update.contains("Find the folder") && update.contains("Classify pending event 1"))
        #expect(update.contains("(92, 76)") && update.contains("over the fixture folder"))
        #expect(image == Data("frame-3".utf8))
        guard case .terminated = stalled.continuation.yield(.callClosed(stale)) else {
            Issue.record("The obsolete model reader was still listening"); return
        }
    }

    @Test func ownerUpdateDuringToolPreservesItsReceipt() async throws {
        let screen = try #require(NSScreen.screens.first)
        let runner = correctionRunner()
        let question = ToolCall(id: "which", name: "ask_owner",
                                arguments: Data(#"{"missing":"target","question":"Which folder?"}"#.utf8))
        runner.ask = { [weak runner] _ in
            _ = runner?.add(ownerWords: "Highlight it too")
            return "Sample folder"
        }
        var rounds = 0
        var received = false
        runner.nextStep = { _, _, turns, _, _ in
            rounds += 1
            if rounds == 1 { return completedCorrection(question) }
            if case let .results(results, _, _, words) = turns.last {
                received = results.first?.id == question.id && results.first?.text.contains("Sample folder") == true
                    && words == ["Highlight it too"]
            }
            return completedCorrection(correctionDone, withAnswer: true)
        }
        let problem = await runCorrection(runner, on: screen)
        #expect(problem == nil && rounds == 2 && received)
    }
}
