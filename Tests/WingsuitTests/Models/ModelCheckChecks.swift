import AppKit
import WingsuitKernel
@testable import Wingsuit

// Moved unchanged from Control/ModelCheck.swift, where it was compiled into the app.
extension ModelCheck {
    /// A stand-in model that clicks where the fixed layout puts Harbor. No credentials or server.
    static func check() async {
        let choice = ModelChoice(provider: .local, baseURL: "", model: "fixture", source: "fixture")
        func report(_ title: String, _ ok: Bool) { WingsuitTests.check("model \(title)", ok) }
        // Harbor is drawn first: the top-left button, 240 by 112 at 40,40 from the bottom left of
        // the 640 by 384 picture, so its centre is at 160,288 from the top left.
        func scripted(_ fault: String) -> Step {
            { _, turns, goal in
                var calls: [ToolCall] = []
                if goal.hasPrefix("Click"), case .request(_, let jpeg) = turns.first, jpeg.starts(with: [0xff, 0xd8]) {
                    let json = fault == "miss" ? #"{"x":0,"y":0}"# : #"{"x":160,"y":288}"#
                    calls = [ToolCall(id: "1", name: "click", arguments: Data(json.utf8))]
                    if fault == "extra" { calls.append(ToolCall(id: "2", name: "clear", arguments: Data("{}".utf8))) }
                } else if goal.hasPrefix("Draw") {
                    let value = fault == "wrong text" ? "Wrong" : "Ready"
                    let json = "{\"kind\":\"label\",\"text\":\"\(value)\"}"
                    calls = [ToolCall(id: "1", name: "show", arguments: Data(json.utf8))]
                }
                return AsyncThrowingStream { output in
                    for call in calls { output.yield(.callClosed(call)) }
                    output.yield(.finished(AgentReply(text: "", calls: calls, anthropicContent: nil)))
                    output.finish()
                }
            }
        }
        for fault in ["", "miss", "extra", "wrong text"] {
            let passed = (try? await run(choice: choice, key: nil, step: scripted(fault), layout: buttons)) != nil
            report(fault.isEmpty ? "sample click and label" : "rejects \(fault)", passed == fault.isEmpty)
        }
        let silent: Step = { _, _, _ in AsyncThrowingStream { _ in } }
        do {
            try await run(choice: choice, key: nil, step: silent, timeout: .milliseconds(25))
            report("timeout", false)
        } catch { report("timeout", error.localizedDescription.contains("timed out")) }
        let stopped = Task { try await run(choice: choice, key: nil, step: silent) }
        stopped.cancel()
        do {
            try await stopped.value
            report("cancellation", false)
        } catch { report("cancellation", error is CancellationError) }
    }
}
