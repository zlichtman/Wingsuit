import Foundation
import WingsuitKernel

/// OpenAI's Responses format, for every request to OpenAI that offers tools: its current models
/// take tools only here (developers.openai.com, "Migrate to the Responses API", checked
/// 2026-12-24). Nothing is stored at OpenAI, so the whole conversation goes out each time.
extension ModelClient {
    func responsesBody(system: String, input: [[String: Any]], tools: [[String: Any]]) -> [String: Any] {
        var body: [String: Any] = ["model": choice.model, "stream": true, "store": false,
                                   "instructions": system, "input": input, "tools": tools, "tool_choice": "auto"]
        if Self.asksLowEffort(choice) { body["reasoning"] = ["effort": "low"] }
        return body
    }

    /// `strict` off: Wingsuit's tools have optional arguments, and it checks every call itself.
    static func responsesTool(name: Any, description: Any, schema: Any) -> [String: Any] {
        ["type": "function", "name": name, "description": description, "parameters": schema, "strict": false]
    }

    /// The transcript, append-only like Claude's: each entry goes out exactly as it first did,
    /// with the model's own reasoning, so OpenAI's prompt cache covers all of it but the end.
    static func responsesInput(_ turns: [AgentTurn]) throws -> [[String: Any]] {
        func words(_ text: String) -> [String: Any] { ["type": "input_text", "text": text] }
        func picture(_ jpeg: Data) -> [String: Any] {
            ["type": "input_image", "image_url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]
        }
        var input: [[String: Any]] = []
        for turn in turns {
            switch turn {
            case .request(let text, let image):
                input.append(["role": "user", "content": [words(text), picture(image)]])
            case .reply(let text, let calls, let raw):
                if let raw, let items = try JSONSerialization.jsonObject(with: raw) as? [[String: Any]] {
                    input += items
                    continue
                }
                if !text.isEmpty || calls.isEmpty {
                    input.append(["role": "assistant", "content": text.isEmpty ? "\u{2026}" : text])
                }
                input += calls.map {
                    ["type": "function_call", "call_id": $0.id, "name": $0.name,
                     "arguments": String(decoding: $0.arguments, as: UTF8.self)]
                }
            case .results(let results, let image, let screenNote, let ownerWords):
                for result in results {
                    let output: Any = result.image.map { [words(result.text), picture($0)] } ?? result.text
                    input.append(["type": "function_call_output", "call_id": result.id, "output": output])
                }
                var parts: [[String: Any]] = []
                if !ownerWords.isEmpty {
                    parts.append(words("The owner said this while you were working: " + ownerWords.joined(separator: " ")))
                }
                if image != nil || !screenNote.isEmpty {
                    parts.append(words(screenNote.isEmpty ? "The screen now:" : "The screen now:\n\(screenNote)"))
                }
                if let image { parts.append(picture(image)) }
                if !parts.isEmpty { input.append(["role": "user", "content": parts]) }
            }
        }
        return input
    }
}
