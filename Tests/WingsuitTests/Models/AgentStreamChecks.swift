import Foundation
import WingsuitKernel
@testable import Wingsuit

/// Synthetic provider events. No app input, network access or account is needed.
enum AgentStreamChecks {
    static func run(_ check: (String, Bool) -> Void) {
        typealias JSON = [String: Any]
        func fragment(_ index: Int, _ id: String?, _ name: String?, _ arguments: Any) -> JSON {
            var function: JSON = ["arguments": arguments]
            if let name { function["name"] = name }
            var entry: JSON = ["index": index, "function": function]
            if let id { entry["id"] = id }
            return ["choices": [["delta": ["tool_calls": [entry]]]]]
        }
        func finish(_ reason: String) -> JSON {
            ["choices": [["finish_reason": reason]]]
        }
        func calls(_ events: [StepEvent]) -> [ToolCall] {
            events.compactMap {
                if case .callClosed(let call) = $0 { return call }
                return nil
            }
        }
        do {
            var reader = ChatStreamReader()
            let partial = fragment(0, "body", "type_text", "{\"text\":\"Hello ")
            let second = fragment(1, "finish", "done", "{}")
            var early = calls(try reader.take(partial))
            early += calls(try reader.take(second))
            check("done waits for interleaved text", early.isEmpty)
            _ = try reader.take(fragment(0, nil, nil, "Sam 🌤️\\nThursday?\"}"))
            let delivered = calls(try reader.take(finish("tool_calls")))
            let expected = Data("{\"text\":\"Hello Sam 🌤️\\nThursday?\"}".utf8)
            check("interleaved calls preserve order and Unicode",
                  delivered.map(\.id) == ["body", "finish"] && delivered.first?.arguments == expected
                    && delivered == reader.reply().calls && reader.end().isEmpty)

            let complete = fragment(0, "draft", "type_text", ["text": "Hi Sam"])
            var fast = ChatStreamReader()
            _ = try fast.take(complete)
            let whole = calls(try fast.take(second))
            check("a complete leading call is available without waiting for the final delta",
                  whole.map(\.id) == ["draft"])

            var cut = ChatStreamReader()
            _ = try cut.take(complete)
            let ended = calls(try cut.take(finish("length")))
            check("a length stop does not release a pending write even with valid JSON",
                  ended.isEmpty && cut.reply().truncated && cut.reply().calls.isEmpty && cut.reply().droppedCalls == 1)

            var duplicate = ChatStreamReader()
            _ = try duplicate.take(complete)
            let once = calls(try duplicate.take(complete)) + calls(try duplicate.take(finish("tool_calls")))
            check("a repeated call ID is delivered exactly once", once.count == 1 && duplicate.reply().calls == once)

            for bad in ["", "[]", 42, ["wrong"]] as [Any] {
                var invalid = ChatStreamReader()
                _ = try invalid.take(fragment(0, "bad", "clear", bad))
                let emitted = calls(try invalid.take(finish("tool_calls")))
                let raw: JSON = ["function": ["name": "clear", "arguments": bad] as JSON]
                let buffered = try ModelClient.chatReply(["choices": [["message": ["tool_calls": [raw]]]]])
                check("invalid arguments cannot become clear-all (\(bad))",
                      emitted.isEmpty && invalid.reply().droppedCalls == 1
                        && buffered.calls.isEmpty && buffered.droppedCalls == 1)
            }

            let block: JSON = ["type": "tool_use", "id": "a", "name": "clear", "input": JSON()]
            var claude = AnthropicStreamReader()
            var transferred: [ToolCall] = []
            let events: [JSON] = [
                ["type": "content_block_start", "index": 0, "content_block": block],
                ["type": "content_block_stop", "index": 0],
                ["type": "message_delta", "delta": ["stop_reason": "max_tokens"]],
                ["type": "message_stop"]
            ]
            for event in events { transferred += calls(try claude.take(event)) }
            let reply = try claude.reply()
            check("a truncated Claude placeholder never becomes clear-all",
                  transferred.isEmpty && reply.calls.isEmpty && reply.truncated && reply.droppedCalls == 1)
        } catch {
            check("synthetic streaming replay completed (\(error))", false)
        }
    }
}
