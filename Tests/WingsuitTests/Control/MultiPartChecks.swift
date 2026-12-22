import AppKit
import WingsuitKernel
@testable import Wingsuit

@MainActor
enum MultiPartChecks {
    static let request = "Search the web for the weather in Paris, then play some jazz, then write a note that says hi"

    static func run() async {
        func check(_ name: String, _ ok: Bool) { WingsuitTests.check(name, ok) }
        guard let screen = NSScreen.screens.first else { check("test display present", false); return }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("Wingsuit-parts-\(UUID().uuidString).md")
        defer { try? FileManager.default.removeItem(at: log) }
        let (history, canvas, executor) = ControlSelfTest.fixture(historyFile: log)
        // Keep the owner's foreground app and local model choices out of the simulation.
        executor.approve = { _ in .declined }
        let runner = TaskRunner(executor: executor, canvas: canvas, history: history)
        runner.driverModel = { _ in nil }
        var looks = 0
        runner.observe = { _, _ in
            looks += 1
            return try ControlSelfTest.grey(looks.isMultiple(of: 2) ? 0.3 : 0.7)
        }
        runner.marks = { _ in [] }
        runner.settle = { _ in }

        func call(_ id: String, _ name: String, _ arguments: String = "{}") -> ToolCall {
            ToolCall(id: id, name: name, arguments: Data(arguments.utf8))
        }
        // The scripted model: one action per reply, the parts in the order asked, a premature
        // done in the second reply, and the owner's added part done before finishing.
        let script: [[ToolCall]] = [
            [call("plan", "update_task", #"{"operation":"plan","parts":["Search the web","play some jazz","write a note"]}"#),
             call("a1", "open_app", #"{"name":"Safari","item":1}"#)],
            [call("a2", "press_keys", #"{"keys":"cmd+t","item":1}"#), call("d2", "done", #"{"message":"Searched."}"#)],
            [call("a3", "type_text", #"{"text":"weather in Paris\n","item":1}"#)],
            [call("weather", "update_task", #"{"operation":"done","item":1,"evidence":"Paris weather results visible"}"#),
             call("a4", "open_app", #"{"name":"Music","item":2}"#)],
            [call("volume", "update_task", #"{"operation":"add","event":1}"#),
             call("a5", "click", #"{"x":300,"y":200,"item":2}"#)],
            [call("jazz", "update_task", #"{"operation":"done","item":2,"evidence":"Jazz playback indicator visible"}"#),
             call("a6", "open_app", #"{"name":"TextEdit","item":3}"#)],
            [call("a7", "type_text", #"{"text":"hi","item":3}"#)],
            [call("note", "update_task", #"{"operation":"done","item":3,"evidence":"The note contains hi"}"#),
             call("a8", "wait", #"{"seconds":0.1,"item":4}"#)],
            [call("checked", "update_task", #"{"operation":"done","item":4,"evidence":"Volume control visible"}"#),
             call("d9", "done", #"{"message":"Searched the weather in Paris, played jazz, wrote the note, and checked the volume."}"#)],
        ]
        var round = 0
        var outcomes: [ToolResult] = []
        var reminders = 0
        var deferred = false
        var added = false
        var addedSeen = false
        var firstRequest = ""
        var grew = true
        var previous: [Data] = []
        runner.nextStep = { [weak runner] _, _, turns, _, _ in
            round += 1
            // What each earlier action was; acted-on calls come back as results, in order.
            if case let .results(results, _, note, words) = turns.last {
                outcomes += results.filter { $0.name != "done" }
                if note.contains("Task record") && note.contains(request) && note.contains(#""parts":["#) { reminders += 1 }
                if results.contains(where: { $0.text.hasPrefix("Finish deferred") }) { deferred = true }
                if words.contains(where: { $0.contains("check the volume") }) || note.contains("check the volume") { addedSeen = true }
            }
            if case let .request(text, _) = turns.first { firstRequest = text }
            // Claude's transcript: every request starts with the one before, unchanged.
            let wire = ((try? ModelClient.anthropicMessages(turns, model: "claude-opus-5-5")) ?? [])
                .map { (try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys])) ?? Data() }
            if !previous.isEmpty, Array(wire.prefix(previous.count)) != previous { grew = false }
            previous = wire
            // Midway, the owner adds a part while the click is on its way.
            if round == 5, !added {
                added = true
                _ = runner?.add(ownerWords: "and after that check the volume")
                return stream([call("a5x", "click", #"{"x":300,"y":200}"#)])
            }
            let index = round <= 5 ? round - 1 : round - 2
            return stream(index < script.count ? script[index] : [call("dz", "done", #"{"message":"?"}"#)])
        }
        var said: String?
        runner.onMessage = { text, streaming, _ in if !streaming, !text.isEmpty { said = text } }
        let ended = AsyncStream<String?>.makeStream()
        runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
        let choice = ModelChoice(provider: .anthropic, baseURL: "http://127.0.0.1", model: "claude-opus-5-5", source: "fixture")
        runner.run(request, choice: choice, key: "test", screen: screen)
        var problem: String?? = .none
        for await end in ended.stream { problem = end }
        check("a three-part request ends normally after its last part (\(round) replies)", problem == .some(nil) && round == 10)
        check("the first request carries the whole request", firstRequest.contains(request))
        let planned = outcomes.filter { $0.id != "a5x" }
        let expected = script.dropLast().flatMap { $0 }.filter { $0.name != "done" }
        check("all planned calls returned receipts in order", planned.map(\.id) == expected.map(\.id)
              && planned.map(\.name) == expected.map(\.name))
        check("the superseded click never ran", outcomes.filter { $0.id == "a5x" }.map { $0.text.hasPrefix("Not run:") } == [true])
        for receipt in planned {
            let accepted = switch receipt.name {
            case "update_task": !receipt.text.hasPrefix("Not run:")
            case "open_app": receipt.text.hasPrefix("Would open ")
            case "press_keys": receipt.text == "Would press cmd+t."
            case "type_text": receipt.id == "a3" ? receipt.text == "Would type 16 characters and then press Return."
                                                : receipt.text == "Would type 2 characters."
            case "click": receipt.text.hasPrefix("Would click ")
            case "wait": receipt.text.hasPrefix("Waited ") || receipt.text.hasPrefix("Did not wait:")
            default: false
            }
            check("dry-run receipt \(receipt.id) · \(receipt.name) · \(receipt.text)", accepted)
        }
        check("a done that came with an action waited for a fresh look", deferred)
        check("every step carried the whole request and current part state (\(reminders) of \(round - 1))",
              reminders == round - 1)
        check("words added midway joined the same task as another part", addedSeen)
        check("Claude's transcript only grew through the three parts", grew && previous.count > 2)
        check("the closing words say what came of each part", said?.contains("weather") == true && said?.contains("jazz") == true
              && said?.contains("note") == true && said?.contains("volume") == true)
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
