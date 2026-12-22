import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    private var localPlanner: ModelChoice {
        ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "planner", source: "LM Studio")
    }

    @Test func unrelatedWorkLeavesTheDriverUnloaded() async throws {
        let screen = try #require(NSScreen.screens.first)
        let f = ControlSelfTest.fixture(historyFile: Project.scratch("idle-driver").appending(path: "history.md"))
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.marks = { _ in [] }
        runner.driverModel = { FastModel.local("small", for: $0) }
        runner.driverAvailable = { _ in
            Issue.record("No navigation target should mean no model load")
            return false
        }
        var used: [String] = []
        runner.nextStep = { model, _, _, _, _ in
            used.append(model.choice.model)
            #expect(model.webSearch == false)
            return AsyncThrowingStream { output in
                output.yield(.finished(AgentReply(text: "Four.", calls: [], anthropicContent: nil)))
                output.finish()
            }
        }
        let result: String? = await withCheckedContinuation { done in
            runner.onEnd = { done.resume(returning: $0) }
            runner.run("2 + 2?", choice: localPlanner, key: nil, screen: screen)
        }
        #expect(result == nil && used == ["planner"])
    }

    @Test func localDriverScope() throws {
        let planner = localPlanner
        let current = LocalServer(name: planner.source, baseURL: planner.baseURL,
                                  models: [planner.model, "fast", "fast", "", "bad\nname"])
        let other = LocalServer(name: "Ollama", baseURL: "http://127.0.0.1:11434/v1", models: ["elsewhere"])
        #expect(LocalDriver.candidates(for: planner, in: [other, current]) == ["fast"])
        let mark = Executor.Mark(role: "button", label: "Library", center: CGPoint(x: 80, y: 60))
        func driver(_ request: String, _ name: String = "fast", choice: ModelChoice? = nil,
                    pointing: Bool = false, marks: [Executor.Mark] = []) -> LocalDriver? {
            LocalDriver(planner: choice ?? planner, model: name, request: request, pointing: pointing, marks: marks)
        }
        var remote = planner
        remote.baseURL = "https://example.invalid/v1"
        let cloud = ModelChoice(provider: .openai, baseURL: ProviderKind.openai.baseURL, model: "planner", source: "OpenAI")
        #expect(driver("Open Notes", "") == nil)
        #expect(driver("Open Notes", "planner") == nil)
        #expect(driver("Open Notes", choice: remote) == nil)
        #expect(driver("Open Notes", choice: cloud) == nil)
        #expect(driver("Open Notes", pointing: true) == nil)
        #expect(driver("Click Library", marks: [mark, mark]) == nil)
        #expect(driver("Click this", marks: [mark]) == nil)
        #expect(driver("Open the image") == nil)
        #expect(driver("Run a command over an unknown target") == nil)
        #expect(driver("Ouvrir Library", marks: [mark]) != nil)
        let fast = try #require(driver("Click Library", marks: [mark]))
        #expect(fast.client.choice.baseURL == planner.baseURL)
        #expect(fast.client.choice.model == "fast" && fast.client.key == nil)
        let request = try fast.client.stepRequest(system: LocalDriver.instructions, turns: fast.turns,
                                                  webSearch: false, maxTokens: nil)
        let data = try #require(request.httpBody)
        let wire = String(decoding: data, as: UTF8.self)
        #expect(wire.contains("Click Library") && wire.contains("80,60"))
        #expect(!wire.contains("image_url") && !wire.contains("run_terminal"))
        let body = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let tools = try #require(body["tools"] as? [[String: Any]])
        let names = tools.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }
        #expect(names == ["click", "done"])
    }

    @Test func localDriverRejectsUnsafeOrIncompleteReplies() async throws {
        let mark = Executor.Mark(role: "button", label: "Library", center: CGPoint(x: 80, y: 60))
        let fast = try #require(LocalDriver(planner: localPlanner, model: "fast", request: "Click Library",
                                            pointing: false, marks: [mark]))
        let click = ToolCall(id: "c", name: "click", arguments: Data(#"{"x":80,"y":60}"#.utf8))
        let other = ToolCall(id: "x", name: "click", arguments: Data(#"{"x":81,"y":60}"#.utf8))
        let command = ToolCall(id: "t", name: "run_terminal", arguments: Data(#"{"text":"date"}"#.utf8))
        func events(_ calls: [ToolCall], cut: Bool = false) -> AsyncThrowingStream<StepEvent, Error> {
            AsyncThrowingStream { output in
                for call in calls { output.yield(.callClosed(call)) }
                output.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: nil, truncated: cut)))
                output.finish()
            }
        }
        let accepted = await fast.proposal(from: events([click]))
        #expect(accepted == click)
        for rejected in [events([]), events([command]), events([click, other]), events([other]), events([click], cut: true)] {
            let result = await fast.proposal(from: rejected)
            #expect(result == nil)
        }
        let stalled = AsyncThrowingStream<StepEvent, Error>.makeStream()
        stalled.continuation.yield(.callClosed(click))
        let timedOut = await fast.proposal(from: stalled.stream, timeout: .milliseconds(20))
        stalled.continuation.finish()
        #expect(timedOut == nil)
    }

    @Test(arguments: [true, false], [true, false])
    func localDriverHandoff(_ complete: Bool, _ cloud: Bool) async throws {
        let screen = try #require(NSScreen.screens.first)
        let planner = cloud ? ModelChoice(provider: .anthropic, baseURL: ProviderKind.anthropic.baseURL,
                                          model: "planner", source: "Anthropic") : localPlanner
        let log = Project.scratch("driver").appending(path: "history.md")
        let f = ControlSelfTest.fixture(historyFile: log)
        let runner = TaskRunner(executor: f.executor, canvas: f.canvas, history: f.history)
        runner.driverModel = { FastModel.local("fast", for: $0) }
        runner.driverAvailable = { $0.choice.model == "fast" }
        var looks = 0
        runner.observe = { _, _ in
            looks += 1
            return try ControlSelfTest.grey(looks == 1 ? 0.3 : 0.7)
        }
        runner.marks = { _ in [] }
        runner.settle = { _ in }
        var used: [String] = []
        var results: [ToolResult] = []
        runner.nextStep = { client, _, turns, _, _ in
            used.append(client.choice.model)
            if client.choice.model == "fast" {
                #expect(client.choice.provider.onDevice && client.key == nil)
            } else if cloud {
                #expect(turns.count == 1)
                if case let .request(text, image) = turns.first {
                    #expect(text.contains("Open Safari") && !image.isEmpty)
                    #expect(!text.contains("Controls in the front window"))
                    if complete { #expect(text.contains("fast model")) }
                } else { Issue.record("Missing planner checkpoint") }
            }
            if case let .results(receipts, _, _, _) = turns.last { results += receipts }
            return AsyncThrowingStream { output in
                if client.choice.model == "fast" {
                    let call = ToolCall(id: "first", name: "open_app", arguments: Data(#"{"name":"Safari"}"#.utf8))
                    output.yield(.callClosed(call))
                    guard complete else { output.finish(throwing: StepProblem.cutOff); return }
                    output.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                } else {
                    output.yield(.finished(AgentReply(text: "Checked.", calls: [], anthropicContent: nil)))
                }
                output.finish()
            }
        }
        let problem: String? = await withCheckedContinuation { done in
            runner.onEnd = { done.resume(returning: $0) }
            runner.run("Open Safari", choice: planner, key: nil, screen: screen)
        }
        #expect(problem == nil)
        #expect(used == ["fast", "planner"])
        let timeline = try #require(f.history.sections().first).entries.compactMap(\.modelStep)
        #expect(timeline.map(\.model) == (complete ? ["fast", "fast", "planner"] : ["fast", "planner"]))
        #expect(timeline.compactMap(\.tool) == (complete ? ["open_app"] : []))
        #expect(timeline.first?.role == .driver && timeline.last?.role == .planner)
        #expect(timeline.last?.detail.contains("Resumed after driver") == true)
        #expect(timeline.allSatisfy { ($0.seconds ?? -1) >= 0 })
        #expect(looks == 2)
        #expect(results.map(\.name) == (complete && !cloud ? ["open_app"] : []))
        let written = try String(contentsOf: log, encoding: .utf8)
        let actions = written.components(separatedBy: "action: open_app").count - 1
        #expect(actions == (complete ? 1 : 0))
        let steps = runner.stepLog.read()
        #expect(steps.last?.model == planner.model)
        if complete {
            #expect(steps.first?.model == "fast" && steps.first?.pictureBytes == 0)
        }
    }
}

extension AllChecks.ControlChecks {
    @Test func localDriverOrderedClauses() async throws {
        let planner = localPlanner
        let today = Executor.Mark(role: "button", label: "Today", center: CGPoint(x: 10, y: 50))
        let month = Executor.Mark(role: "button", label: "Month", center: CGPoint(x: 95, y: 50))
        let moved = Executor.Mark(role: "button", label: "Today", center: CGPoint(x: 100, y: 80))
        let first = try #require(LocalDriver(planner: planner, model: "fast",
            request: "Open Calendar, then click Today and then click Month.", pointing: false, marks: [moved]))
        func words(_ driver: LocalDriver) -> [String] {
            if case .results(_, nil, _, let words) = driver.turns.first { return words }
            return []
        }
        func answer(_ call: ToolCall) -> AsyncThrowingStream<StepEvent, Error> {
            AsyncThrowingStream { out in
                out.yield(.callClosed(call))
                out.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                out.finish()
            }
        }
        let open = ToolCall(id: "call_0", name: "open_app", arguments: Data(#"{"name":"Calendar"}"#.utf8))
        let clickToday = ToolCall(id: "call_0", name: "click", arguments: Data(#"{"x":10,"y":50}"#.utf8))
        let clickMonth = ToolCall(id: "call_0", name: "click", arguments: Data(#"{"x":95,"y":50}"#.utf8))
        let stale = ToolCall(id: "call_0", name: "click", arguments: Data(#"{"x":100,"y":80}"#.utf8))
        #expect(words(first) == ["Open Calendar, then click Today and then click Month."])
        let opening = await first.proposal(from: answer(open))
        #expect(opening == open)
        let launched = ToolResult(id: "1", name: "open_app", text: "Clicked Calendar in the Dock; it is open and in front.")
        let second = try #require(first.next(after: launched, changed: true, interrupted: false,
                                              ownerChanged: false, marks: [today, month], verifiedFront: true))
        #expect(words(second) == words(first))
        let outdated = await second.proposal(from: answer(stale))
        let early = await second.proposal(from: answer(clickMonth))
        let current = await second.proposal(from: answer(clickToday))
        #expect(outdated == nil && early == nil && current == clickToday)
        let clicked = ToolResult(id: "2", name: "click", text: "Clicked “Today”.")
        let third = try #require(second.next(after: clicked, changed: true, interrupted: false,
                                               ownerChanged: false, marks: [month], verifiedFront: true))
        #expect(words(third) == words(first))
        let last = await third.proposal(from: answer(clickMonth))
        #expect(last == clickMonth)
        let finished = ToolResult(id: "3", name: "click", text: "Clicked “Month”.")
        #expect(third.next(after: finished, changed: true, interrupted: false,
                           ownerChanged: false, marks: [today], verifiedFront: true) == nil)
        #expect(first.repeats(open, marks: []))
        #expect(second.repeats(stale, marks: [moved]))
        #expect(!second.repeats(clickMonth, marks: [month]))
    }

    @Test func localDriverStopsWithoutEvidence() throws {
        let planner = localPlanner
        let today = Executor.Mark(role: "button", label: "Today", center: CGPoint(x: 60, y: 10))
        let month = Executor.Mark(role: "button", label: "Month", center: CGPoint(x: 90, y: 10))
        for request in ["", "Today\nMonth", "Today" + String(repeating: "a", count: 512), "NotToday"] {
            #expect(LocalDriver(planner: planner, model: "fast", request: request, pointing: false, marks: [today]) == nil)
        }
        let send = Executor.Mark(role: "button", label: "Send", center: .zero)
        #expect(LocalDriver(planner: planner, model: "fast", request: "Click Send", pointing: false, marks: [send]) == nil)
        let first = try #require(LocalDriver(planner: planner, model: "fast", request: "Click Today then click Month",
                                              pointing: false, marks: [today]))
        func mayContinue(_ text: String = "Clicked “Today”.", changed: Bool = true, interrupted: Bool = false,
                         ownerChanged: Bool = false, verified: Bool = true, marks: [Executor.Mark]? = nil) -> Bool {
            let result = ToolResult(id: "one", name: "click", text: text)
            return first.next(after: result, changed: changed, interrupted: interrupted, ownerChanged: ownerChanged,
                              marks: marks ?? [month], verifiedFront: verified) != nil
        }
        #expect(mayContinue())
        #expect(!mayContinue(changed: false))
        #expect(!mayContinue(interrupted: true))
        #expect(!mayContinue(ownerChanged: true))
        #expect(!mayContinue(verified: false))
        #expect(!mayContinue(marks: [month, month]))
        #expect(!mayContinue(marks: []))
        for outcome in ["Not done: declined", "Not run: interrupted", "Unverified: click", "Would click “Today”.",
                        "Clicked “Wrong”.", "Clicked that spot.", "Stopped."] {
            #expect(!mayContinue(outcome))
        }
    }
}

extension AllChecks.ControlChecks {
    @Test func compoundNavigationDelegatesOneNamedLaunchAndPreservesTheFullRequest() async throws {
        let words = "Okay, could you open Calendar and check tomorrow’s events there? Then save a screenshot and make a Wingsuit note."
        let cue = Pointing(word: "there", time: 2, point: .zero, target: "Private window title")
        let unrelated = Executor.Mark(role: "button", label: "Open", center: .zero)
        let pilot = try #require(LocalDriver.first(using: FastModel.fixture(localPlanner, "fast"), request: words,
                                                  pointing: [cue], marks: [unrelated]))
        #expect(pilot.singleLaunch && !pilot.compactRequest && pilot.clickTarget == nil)
        #expect(pilot.client.allowedTools == ["open_app", "done"] && pilot.client.key == nil)
        guard case .results(_, nil, let hint, let original) = pilot.turns.first else {
            Issue.record("Only a named application and the original request should reach the helper.")
            return
        }
        #expect(original == [words] && hint.contains("Calendar") && !hint.contains("Private window"))
        let seen = try ControlSelfTest.grey()
        #expect(pilot.stillMatches(in: seen, marks: []))
        let competing = Executor.Mark(role: "button", label: "Calendar", center: .zero)
        #expect(!pilot.stillMatches(in: seen, marks: [competing]))
        let launch = ToolCall(id: "tool", name: "open_app", arguments: Data(#"{"name":"Calendar"}"#.utf8))
        func reply(_ call: ToolCall, text: String = "") -> AsyncThrowingStream<StepEvent, Error> {
            AsyncThrowingStream { stream in
                stream.yield(.finished(AgentReply(text: text, calls: [call], anthropicContent: nil)))
                stream.finish()
            }
        }
        let valid = await pilot.proposal(from: reply(launch))
        #expect(valid == launch)
        for call in [
            ToolCall(id: "a", name: "open_app", arguments: Data(#"{"name":"Calculator"}"#.utf8)),
            ToolCall(id: "b", name: "open_app", arguments: Data(#"{"name":"Calendar","item":1}"#.utf8)),
            ToolCall(id: "c", name: "open_app", arguments: Data(#"{"name":"Calendar","next_control":"Today"}"#.utf8)),
            ToolCall(id: "d", name: "click", arguments: Data(#"{"x":0,"y":0}"#.utf8)),
            ToolCall(id: "e", name: "done", arguments: Data("{}".utf8))
        ] {
            let proposed = await pilot.proposal(from: reply(call))
            #expect(proposed == nil)
        }
        let extra = await pilot.proposal(from: reply(launch, text: "Task completed"))
        #expect(extra == nil)
        let receipt = ToolResult(id: "tool", name: "open_app", text: "Clicked Calendar in the Dock; it is open and in front.")
        let next = Executor.Mark(role: "button", label: "Events", center: CGPoint(x: 80, y: 25))
        #expect(pilot.next(after: receipt, changed: true, interrupted: false, ownerChanged: false,
                           marks: [next], verifiedFront: true) == nil)
    }

    @Test func compoundNavigationLeavesAmbiguousTargetsAndEarlyReferencesWithPlanner() {
        func first(_ words: String, cue: String? = nil, marks: [Executor.Mark] = [],
                   planner: ModelChoice? = nil) -> LocalDriver? {
            let points = cue.map { [Pointing(word: $0, time: 1, point: nil, target: nil)] } ?? []
            return LocalDriver.first(using: FastModel.fixture(planner ?? localPlanner, "fast"), request: words,
                                     pointing: points, marks: marks)
        }
        let words = "Please open Calendar and check tomorrow."
        #expect(first(words)?.singleLaunch == true)
        #expect(first("Please open Screenshot and check the settings.") == nil)
        #expect(first("Please open Calendar or Calculator, whichever is easier.") == nil)
        #expect(first("Open Calendar or Calculator") == nil)
        #expect(first("Please open Calendar or Passwords, whichever is easier.") == nil)
        #expect(first("Please open Calendar or PasswordsBackup or Passwords.") == nil)
        #expect(first("Please open CalendarBackup and check tomorrow.") == nil)
        #expect(first("In CalendarBackup's place, please open Calendar and check tomorrow.")?.singleLaunch == true)
        #expect(first("Please open Passwords and check the list.") == nil)
        #expect(first("Keep this visible and open Calendar.", cue: "this") == nil)
        #expect(first(words, cue: "missing") == nil)
        #expect(first(words, marks: [.init(role: "button", label: "Calendar", center: .zero)]) == nil)
        let cloud = ModelChoice(provider: .anthropic, baseURL: ProviderKind.anthropic.baseURL,
                                model: "planner", source: ProviderKind.anthropic.name)
        #expect(first(words, planner: cloud) == nil)
        #expect(first("Open Calendar", planner: cloud)?.compactRequest == true)
    }

    @Test func correctedLaunchPreservesContextAndCannotChain() throws {
        let prior = "Find the staff meeting after the page is saved."
        let latest = "Open Calendar."
        func corrected(_ words: String, previous: String? = nil, marks: [Executor.Mark] = [],
                       pointing: [Pointing] = []) -> LocalDriver? {
            LocalDriver.first(using: FastModel.fixture(localPlanner, "fast"), request: words,
                              pointing: pointing, marks: marks, previous: previous ?? prior)
        }
        let driver = try #require(corrected(latest))
        #expect(driver.singleLaunch && !driver.compactRequest && driver.clickTarget == nil)
        guard case .results(_, nil, let hint, let update) = driver.turns.first else {
            Issue.record("Expected a text-only switch proposal.")
            return
        }
        #expect(update == [latest] && hint.contains(prior))
        #expect(corrected("Open it.", previous: latest) == nil)
        #expect(corrected(latest, previous: String(repeating: "é", count: 512)) == nil)
        #expect(corrected(latest, previous: "  ") == nil)
        #expect(corrected(latest, pointing: [Pointing(word: "Calendar", time: 1, point: nil, target: nil)]) == nil)
        #expect(corrected("Click Today", marks: [.init(role: "button", label: "Today", center: .zero)]) == nil)
    }
}

extension FastModel {
    static func fixture(_ planner: ModelChoice, _ id: String) -> FastModel? {
        local(id, for: planner).flatMap { FastModel(planner: planner, choice: $0, keyFor: { _ in nil }) }
    }
}

extension LocalDriver {
    @MainActor init?(planner: ModelChoice, model: String, request: String, pointing: Bool,
                     marks: [Executor.Mark], nextControl: String? = nil) {
        guard planner.provider.onDevice, let pair = FastModel.fixture(planner, model) else { return nil }
        self.init(using: pair, request: request, pointing: pointing, marks: marks, nextControl: nextControl)
    }
}
