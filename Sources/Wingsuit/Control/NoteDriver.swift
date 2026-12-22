import Foundation
import WingsuitKernel

extension LocalDriver {
    /// A single, text-only proposal. This model cannot see desktop tools,
    /// approve an action, edit an existing note or claim the task is finished.
    @MainActor final class NaturalNote {
        nonisolated static let tool = "draft_note"
        nonisolated static var schema: [String: Any] {
            let fields: [String: Any] = [
                "decision": ["type": "string", "enum": ["note", "answer", "decline"]] as [String: Any],
                "text": ["type": "string", "description": "One plain note in the owner's words, or empty to decline."]
            ]
            let parameters: [String: Any] = ["type": "object", "required": ["decision", "text"],
                                            "properties": fields, "additionalProperties": false]
            return ["type": "function", "function": [
                "name": tool, "description": "Propose a new Wingsuit note or decline.", "parameters": parameters
            ]]
        }

        let client: ModelClient
        let turns: [AgentTurn]
        let prompt: String
        private let words: String
        private let event: Int?
        private var attempted = false

        init?(planner: ModelChoice, model: String, task: TaskRecord, afterContentQuestion: Bool = false,
              pointing: Bool = false) {
            guard !Task.isCancelled, !pointing, LocalDriver.valid(model),
                  var host = LocalDriver.host(for: planner), model != host.model,
                  task.phase == .running, task.research == nil, task.parts.count == 1,
                  let part = task.parts.first, part.status == .todo, part.lastTool == nil,
                  part.deadline == nil, part.text == task.original,
                  Self.compact(task.original, question: afterContentQuestion) else { return nil }
            host.model = model
            guard host.provider.onDevice, host.isConfigured else { return nil }

            let context: String
            let intent: String
            if afterContentQuestion {
                guard task.events.count == 1, let answer = task.pending,
                      let question = answer.question, !question.isEmpty,
                      Self.compact(answer.words) else { return nil }
                event = answer.id
                words = answer.words
                context = "Original request: " + task.original + "\nThe owner was asked for the contents."
                intent = "Use answer only if the original request explicitly asked for a new Wingsuit note and the current words unmistakably supply its contents. Decline corrections, new requests and ambiguous answers."
            } else {
                guard task.events.isEmpty, task.observation <= 1, Self.tokens(task.original).count >= 3 else { return nil }
                event = nil
                words = task.original
                context = "Single request."
                intent = "Use note only for an explicit request to show one new Wingsuit note with the complete contents supplied in this request."
            }
            prompt = """
            Call draft_note once. \(intent) Decline everything else, including an app, file, edit, research, question, condition, negation, approval or any second action.
            Copy only the supplied contents in order. Keep quantities and units exactly. For lists use one item per line. Omit only speech fillers, repeated stutters and list connectors. No invented title or items. /no_think
            """
            client = ModelClient(choice: host, key: nil, webSearch: false, allowedTools: [Self.tool])
            turns = [.results([], image: nil, screenNote: context, ownerWords: [words])]
        }

        private static func compact(_ input: String, question: Bool = false) -> Bool {
            let excluded = question ? "<>" : "?？¿؟<>"
            return !input.isEmpty && input.utf8.count <= 384 && !input.contains(where: { excluded.contains($0) }) &&
                input.split(whereSeparator: \.isNewline).count <= 10 && !tokens(input).isEmpty
        }

        func proposal(from events: AsyncThrowingStream<StepEvent, Error>,
                      timeout: Duration = .seconds(4)) async -> [ToolCall]? {
            guard !attempted, !Task.isCancelled else { return nil }
            attempted = true
            guard let reply = await LocalDriver.completeReply(from: events, timeout: timeout),
                  !Task.isCancelled, reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let call = reply.calls.first, call.name == Self.tool, call.arguments.count <= 2048,
                  let fields = try? JSONDecoder().decode([String: String].self, from: call.arguments),
                  fields.count == 2, fields["decision"] == (event == nil ? "note" : "answer"),
                  let text = fields["text"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  grounded(text) else { return nil }
            // Never forward the model's tool or ID. Only these exact arguments
            // reach the normal pending-event and presentation checks.
            var calls = [ToolCall]()
            if let event {
                let answer: [String: Any] = ["operation": "answer", "event": event, "item": 1]
                guard let data = try? JSONSerialization.data(withJSONObject: answer, options: [.sortedKeys]) else { return nil }
                calls.append(ToolCall(id: "note-answer-\(event)", name: "update_task", arguments: data))
            }
            let note = ["kind": "note", "purpose": "requested_note", "text": text]
            guard let data = try? JSONEncoder().encode(note) else { return nil }
            calls.append(ToolCall(id: "note-show-\(event ?? 0)", name: "show", arguments: data))
            return calls
        }

        private struct Word {
            let value: String
            let segment: Int
            var numbered: Bool { value.contains(where: \.isNumber) }
        }

        /// Treat line breaks, list markers and punctuation as formatting,
        /// keeping decimal points, signs, currency and units bound to numbers.
        private static func tokens(_ text: String) -> [Word] {
            let chars = Array(text.lowercased())
            var result = [Word](), token = "", segment = 0
            func flush() {
                if !token.isEmpty { result.append(Word(value: token, segment: segment)) }
                token = ""
            }
            for (i, c) in chars.enumerated() {
                let nextDigit = i + 1 < chars.count && chars[i + 1].isNumber
                if c.isWhitespace {
                    flush()
                    if c.isNewline { segment += 1 }
                } else if ".,;:!，。；、！".contains(c) && !(token.last?.isNumber == true && nextDigit) {
                    flush()
                    segment += 1
                } else if token.isEmpty && "•◦▪‣*–—-+".contains(c) && !nextDigit {
                    continue
                } else if !"“”\"".contains(c) {
                    token.append(c)
                }
            }
            flush()
            return result
        }

        /// Owner words must remain in order. A short introductory phrase may
        /// precede a direct note. Between list items tolerate short spoken
        /// connectors, never an omitted quantity, separate item or trailing task.
        private func grounded(_ text: String) -> Bool {
            guard Self.compact(text), !text.unicodeScalars.contains(where: {
                CharacterSet.controlCharacters.contains($0) && !$0.properties.isWhitespace
            }) else { return false }
            let source = Self.tokens(words), output = Self.tokens(text)
            guard source.filter(\.numbered).map(\.value) == output.filter(\.numbered).map(\.value) else { return false }
            var cursor = 0, omitted = 0, matched = Set<Int>()
            for (i, word) in output.enumerated() {
                let start = cursor
                while cursor < source.count && source[cursor].value != word.value { cursor += 1 }
                guard cursor < source.count else { return false }
                if word.numbered, cursor + 1 < source.count, source[cursor + 1].segment == source[cursor].segment {
                    guard i + 1 < output.count, output[i + 1].value == source[cursor + 1].value else { return false }
                }
                let gap = cursor - start
                if i == 0, event == nil {
                    guard (1...10).contains(gap), source[cursor].segment <= 1 else { return false }
                } else if gap > 0 {
                    let repeated = start > 0 && source[start..<cursor].allSatisfy { $0.value == source[start - 1].value }
                    if !repeated {
                        guard gap <= 4, i > 0, word.segment != output[i - 1].segment else { return false }
                        omitted += gap
                    }
                }
                matched.insert(source[cursor].segment)
                cursor += 1
            }
            guard omitted <= 6, let last = output.last, source[cursor...].allSatisfy({ $0.value == last.value }) else { return false }
            let first = matched.min() ?? 0
            return source[..<cursor].allSatisfy { $0.segment < first || matched.contains($0.segment) }
        }
    }
}
