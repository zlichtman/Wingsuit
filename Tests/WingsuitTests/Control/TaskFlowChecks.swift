import AppKit
import WingsuitKernel
@testable import Wingsuit

/// Control loop regression checks with fake pictures and a scripted provider.
/// No application is opened, no keys are posted and no draft is sent.
@MainActor
enum TaskFlowChecks {
    static func run() async {
        func check(_ title: String, _ ok: Bool) { WingsuitTests.check(title, ok) }
        let message = "Hi Jo 👋\n[reply]\n\nAlex\n> Earlier message"
        let edit = FieldEdit(before: message, selection: (message as NSString).range(of: "[reply]"),
                             inserting: "Thursday works.\nSee you then.")
        check("draft preserves signature, emoji and quoted history",
              edit?.matches("Hi Jo 👋\nThursday works.\nSee you then.\n\nAlex\n> Earlier message") == true)
        check("partial writing cannot report success", edit?.matches("Thursday works.") == false)
        check("invalid selection does not replace the body",
              FieldEdit(before: "👋", selection: NSRange(location: 1, length: 0), inserting: "x") == nil)
        func call(_ name: String, _ arguments: String = "{}") -> ToolCall {
            ToolCall(id: name, name: name, arguments: Data(arguments.utf8))
        }
        let done = call("done")
        let click = call("click", #"{"x":20,"y":22}"#)
        let write = call("type_text", #"{"text":"Thursday works."}"#)
        for invalid in [call("clear", #"{"id":12}"#), call("done", #"{"message":true}"#),
                        call("show"), call("type_text", #"{"content":"oops"}"#), call("click", #"{"x":12}"#)] {
            check("invalid \(invalid.name) refused", TaskProgress.arguments(for: invalid) == nil)
        }
        var task = TaskProgress("Find my Morning playlist in Spotify")
        let failed = ToolResult(id: click.id, name: click.name, text: "Not done: stale")
        task.record([failed], action: click, changed: false)
        task.record([failed], action: click, changed: false)
        check("block repeated dead-end actions", task.refusal(for: click) != nil)
        task.record([failed], action: click, changed: false)
        check("offer a redirect before the step limit", task.needsHelp)
        task.redirect(["Morning Walk, not Morning Run"])
        check("redirect keeps goal and clears stall", task.goal.contains("Spotify") &&
              task.stepState.contains("Walk") && !task.needsHelp && task.refusal(for: click) == nil)
        task.record([ToolResult(id: write.id, name: write.name, text: "Unverified: partial")], action: write, changed: true)
        check("no duplicate uncertain draft", task.refusal(for: write) != nil)
        let finish = ToolResult(id: "done", name: "done", text: "Finished.")
        check("failure overrides done", !TaskProgress.canFinish([failed, finish]))
        check("question before done needs another turn", !TaskProgress.canFinish([
            ToolResult(id: "q", name: "ask_owner", text: "The newest one"), finish]))

        guard let screen = NSScreen.screens.first else { check("test display present", false); return }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("Wingsuit-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: log) }
        let history = History(file: log)
        let canvas = Canvas { complete in complete(nil) }
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        canvas.dryRun = true
        let runner = TaskRunner(executor: executor, canvas: canvas, history: history)
        var looks = 0
        runner.observe = { _, _ in
            looks += 1
            return try ControlSelfTest.grey(looks.isMultiple(of: 2) ? 0.25 : 0.75)
        }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        var round = 0
        var resumed = false
        var deferred = false
        var corrected = false
        let answer = ToolCall(id: "answer", name: "update_task", arguments: Data(#"{"operation":"answer","event":1,"item":1}"#.utf8))
        let change = ToolCall(id: "change", name: "update_task", arguments: Data(#"{"operation":"change","event":2,"item":1}"#.utf8))
        let verified = ToolCall(id: "checked", name: "update_task", arguments: Data(#"{"operation":"done","item":1,"evidence":"Requested playlist page visible with playback stopped"}"#.utf8))
        runner.ask = { _ in "Morning Walk" }
        runner.nextStep = { [weak runner] _, _, turns, _, _ in
            round += 1
            let calls: [ToolCall]
            if round == 1 {
                calls = [call("ask_owner", #"{"missing":"target","question":"Which playlist?"}"#), done]
            } else if round == 2 {
                _ = runner?.add(ownerWords: "Only open it")
                calls = [write, done]
            } else if round <= 8 {
                if round == 3, case let .results(results, _, _, words) = turns.last {
                    corrected = results.allSatisfy { $0.text.hasPrefix("Not run") } && words == ["Only open it"]
                }
                if round == 4, case let .results(results, _, _, _) = turns.last {
                    deferred = results.last?.text.hasPrefix("Finish deferred") == true
                }
                calls = [answer, change, call("click", #"{"x":"wrong","y":2}"#), done]
                // Use distinct actions after the mixed failure so the stall guard can stay on.
                if round == 4 { return stream([click]) }
                if round > 3 {
                    return stream([call("show", #"{"html":"<b>Checking</b>","id":"progress"}"#)])
                }
            } else {
                if case let .request(text, _) = turns.last {
                    resumed = turns.count == 1 && text.contains("Morning Walk") &&
                        text.contains("Only open it") && text.contains("Spotify")
                }
                calls = [verified, done]
            }
            return stream(calls)
        }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1", model: "fixture", source: "fixture")
        runner.run("Find my Morning playlist in Spotify", choice: choice, key: nil, screen: screen)
        for await problem in ended.stream { check("scripted task ends normally", problem == nil && round == 9) }
        check("a new instruction supersedes a pending action", corrected)
        check("mixed completion waits for a fresh view", deferred)
        check("small-context renewal keeps the goal, answer and correction", resumed)
        check("follow-up memory includes the correction", runner.memory.last?.contains("Only open it") == true)
        check("a private answer stays out of follow-up memory", runner.memory.last?.contains("Morning Walk") == false)
        let saved = history.sections().first
        check("local history keeps the submitted question and answer once",
              saved?.runID != nil && saved?.entries.filter { $0.kind == "question" }.map(\.text) == ["Which playlist?"] &&
              saved?.entries.filter { $0.kind == "answer" }.map(\.text) == ["Morning Walk"])
        check("practice cannot claim a completed task", saved?.entries.contains { $0.kind == "outcome" } == false)
        let overflow = ModelError.provider(status: 400, message: "context_length_exceeded")
        check("context errors distinct from other rejections", overflow.contextFull &&
              !ModelError.provider(status: 401, message: "context length").contextFull &&
              !ModelError.provider(status: 400, message: "invalid tool choice").contextFull)
        var attempts = 0
        var freshView = false
        let initialLooks = looks
        runner.nextStep = { _, _, turns, _, _ in
            attempts += 1
            if attempts == 1 { return stream([call("ask_owner", #"{"missing":"target","question":"Which playlist?"}"#)]) }
            if attempts == 2 { return AsyncThrowingStream { $0.finish(throwing: overflow) } }
            if case let .request(text, _) = turns.last {
                freshView = turns.count == 1 && looks == initialLooks + 3 && text.contains("Morning Walk") &&
                    text.contains("Only open it") && text.contains("Continue in Spotify")
            }
            return stream([answer, verified, done])
        }
        let recovered = AsyncStream<String?>.makeStream()
        runner.onEnd = { recovered.continuation.yield($0); recovered.continuation.finish() }
        runner.run("Continue in Spotify", choice: choice, key: nil, screen: screen)
        for await problem in recovered.stream {
            check("context rejection recovers once with a fresh view and instructions", problem == nil && attempts == 3 && freshView)
        }
        runner.forget()
        check("forget clears task memory", runner.memory.isEmpty)
    }

    private static func stream(_ calls: [ToolCall]) -> AsyncThrowingStream<StepEvent, Error> {
        AsyncThrowingStream { continuation in
            for call in calls {
                continuation.yield(.callOpened(name: call.name))
                continuation.yield(.callClosed(call))
            }
            continuation.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: nil)))
            continuation.finish()
        }
    }
}
