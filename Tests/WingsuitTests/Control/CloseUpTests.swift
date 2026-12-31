import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func aCloseUpIsSharperCutToTheScreenAndMapsBack() throws {
        let seen = try ControlSelfTest.grey()
        let size = seen.pixelSize
        let area = CGRect(x: size.width - 60, y: 20, width: 200, height: 30)
        let plan = try #require(ScreenEyes.CloseUp.plan(area, seen: seen, backing: 2))
        #expect(plan.area == CGRect(x: size.width - 60, y: 20, width: 60, height: 30))
        #expect(plan.size.width > plan.area.width && plan.size.width <= max(size.width, size.height))
        // The middle of the close-up is the middle of what it shows.
        let zoom = plan.size.width / plan.area.width
        #expect(abs(plan.area.minX + plan.size.width / 2 / zoom - plan.area.midX) < 1)
        #expect(ScreenEyes.CloseUp.plan(CGRect(x: -50, y: 0, width: 20, height: 20), seen: seen, backing: 2) == nil)
    }

    /// A close-up changes nothing on the Mac, but whatever the same reply does next was decided
    /// without it, so that waits for the model to see it.
    @Test @MainActor func nothingActsOnACloseUpNotYetSeen() async throws {
        _ = NSApplication.shared
        let screen = try #require(NSScreen.screens.first)
        let fixture = ControlSelfTest.fixture(historyFile: Project.scratch("closeup").appending(path: "history.md"))
        let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
        runner.observe = { _, _ in try ControlSelfTest.grey() }
        runner.settle = { _ in }
        runner.marks = { _ in [] }
        runner.closeUp = { area, _ in .init(area: area, size: CGSize(width: area.width * 2, height: area.height * 2), jpeg: Data("close".utf8)) }
        var results: [ToolResult] = []
        var rounds = 0
        runner.nextStep = { _, _, turns, _, _ in
            rounds += 1
            if case .results(let given, _, _, _) = turns.last { results = given }
            let calls = rounds == 1
                ? [ToolCall(id: "a", name: "look_closer", arguments: Data(#"{"x":10,"y":10,"width":40,"height":20}"#.utf8)),
                   ToolCall(id: "b", name: "click", arguments: Data(#"{"x":20,"y":15}"#.utf8))]
                : [ToolCall(id: "c", name: "done", arguments: Data(#"{"result":"answer","message":"It says 42."}"#.utf8))]
            return AsyncThrowingStream { output in
                calls.forEach { output.yield(.callClosed($0)) }
                output.yield(.finished(AgentReply(text: "", calls: calls, providerContent: nil)))
                output.finish()
            }
        }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        runner.run("What does the small label say?", choice: ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "fixture", source: "fixture"),
                   key: nil, screen: screen)
        for await problem in ended.stream { #expect(problem == nil) }
        #expect(rounds == 2 && results.count == 2)
        #expect(results.first?.image == Data("close".utf8) && results.first?.text.contains("enlarged 2.00 times") == true)
        #expect(results.last?.text.hasPrefix("Not run:") == true)
    }
}
