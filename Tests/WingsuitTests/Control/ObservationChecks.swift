import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks {
    @Suite struct ObservationChecks {
        @Test func settlingNeedsTwoQuietFramesAfterTheLastChange() async throws {
            let dark = try await ControlSelfTest.grey(0.2)
            let light = try await ControlSelfTest.grey(0.8)
            let frames = [dark, dark, light, light, light]
            var count = 0
            await Executor.settle(until: .distantFuture) {
                count += 1
                guard count <= frames.count else { throw ScreenEyes.Problem.noPicture }
                return frames[count - 1].image
            }
            #expect(count == 5)
            await Executor.settle(until: .distantPast) {
                count += 1
                return dark.image
            }
            #expect(count == 5)
        }

        @Test func cancellingStopsSettling() async throws {
            let sample = try await ControlSelfTest.grey()
            let reads = await Task {
                var count = 0
                await Executor.settle(until: .distantFuture) {
                    count += 1
                    withUnsafeCurrentTask { $0?.cancel() }
                    return sample.image
                }
                return count
            }.value
            #expect(reads == 1)
        }

        @Test func changedScreenKeepsControlsForTextOnlyModels() {
            let turns: [AgentTurn] = [
                .request(text: "Find the next page", image: Data("old".utf8)),
                .reply(text: "", calls: [ToolCall(id: "a", name: "scroll", arguments: Data("{}".utf8))],
                       anthropicContent: nil),
                .results([ToolResult(id: "a", name: "scroll", text: "Scrolled.")], image: Data("new".utf8),
                         screenNote: "Next page at 120,80", ownerWords: ["Use the next page"])
            ]
            func parts(_ messages: [[String: Any]]) -> [[String: Any]] {
                messages.flatMap { $0["content"] as? [[String: Any]] ?? [] }
            }
            let text = parts(ModelClient.chatMessages(turns, textOnly: true))
            let words = text.compactMap { $0["text"] as? String }
            #expect(words.first == "Find the next page")
            #expect(words.last?.contains("Next page at 120,80") == true)
            #expect(words.contains { $0.contains("Use the next page") })
            #expect(text.allSatisfy { $0["type"] as? String == "text" })

            let vision = parts(ModelClient.chatMessages(turns, textOnly: false))
            let pictures = vision.compactMap { ($0["image_url"] as? [String: String])?["url"] }
            #expect(pictures == ["data:image/jpeg;base64," + Data("new".utf8).base64EncodedString()])
        }

        @Test @MainActor func checkpointReadsControlsOncePerObservation() async throws {
            _ = NSApplication.shared
            let screen = try #require(NSScreen.screens.first)
            let fixture = ControlSelfTest.fixture(historyFile: Project.scratch("checkpoint").appending(path: "history.md"))
            let runner = TaskRunner(executor: fixture.executor, canvas: fixture.canvas, history: fixture.history)
            let sample = try ControlSelfTest.grey()
            var observations = 0
            var reads = 0
            var rounds = 0
            var resumed = false
            runner.observe = { _, _ in observations += 1; return observations.isMultiple(of: 2) ? try ControlSelfTest.grey(0.8) : sample }
            runner.settle = { _ in }
            runner.marks = { _ in
                reads += 1
                return [Executor.Mark(role: "button", label: "Page \(observations)", center: CGPoint(x: 40, y: 40))]
            }
            runner.nextStep = { _, _, turns, _, _ in
                rounds += 1
                if rounds == 9, case let .request(text, _) = turns.last {
                    resumed = turns.count == 1 && text.contains("Page 9")
                }
                let call = ToolCall(id: "test-\(rounds)", name: rounds < 9 ? "scroll" : "done",
                                    arguments: Data((rounds < 9 ? "{\"x\":40,\"y\":40,\"dy\":\(rounds*80)}" : "{}").utf8))
                return AsyncThrowingStream { output in
                    output.yield(.callOpened(name: call.name))
                    output.yield(.callClosed(call))
                    output.yield(.finished(AgentReply(text: "", calls: [call], anthropicContent: nil)))
                    output.finish()
                }
            }
            let ended = AsyncStream<String?>.makeStream()
            runner.onEnd = { ended.continuation.yield($0); ended.continuation.finish() }
            let choice = ModelChoice(provider: .local, baseURL: "http://127.0.0.1:1234/v1", model: "fixture", source: "fixture")
            runner.run("Review the page sequence", choice: choice, key: nil, screen: screen)
            for await problem in ended.stream { #expect(problem == nil, "After \(rounds) steps: \(problem ?? "ok")") }
            #expect(resumed)
            #expect(observations == 9)
            #expect(reads == observations)
        }
    }
}
