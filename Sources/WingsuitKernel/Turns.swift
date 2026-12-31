import Foundation

/// One tool call the model made: its id, the tool's name, and the arguments as JSON.
package struct ToolCall: Sendable, Equatable {
    package let id: String
    package let name: String
    package let arguments: Data
    /// What the provider attached to the call (`extra_content`, as JSON), such as Gemini's thought
    /// signature. It goes back with the call unchanged.
    package let extra: Data?

    package init(id: String, name: String, arguments: Data, extra: Data? = nil) {
        self.id = id
        self.name = name
        self.arguments = arguments
        self.extra = extra
    }
}

/// What came of a tool call, in words the model reads.
package struct ToolResult: Sendable, Equatable {
    package let id: String
    package let name: String
    package let text: String
    /// A picture the call asked for (JPEG), sent with the result.
    package let image: Data?

    package init(id: String, name: String, text: String, image: Data? = nil) {
        self.id = id
        self.name = name
        self.text = text
        self.image = image
    }
}

/// One entry of a task's transcript, kept in Wingsuit's own form and written out in each
/// provider's wire format. Entries are only ever added, and Claude and OpenAI get them exactly as
/// first sent (`anthropicMessages`, `responsesInput`); other models get only the newest picture.
package enum AgentTurn: Sendable {
    /// The owner's request, with a picture of the screen.
    case request(text: String, image: Data)
    /// The model's reply: its words, its tool calls, and for Anthropic and OpenAI the exact
    /// content to send back unchanged (thinking included).
    case reply(text: String, calls: [ToolCall], providerContent: Data?)
    /// What the tool calls did, and the screen afterwards: a picture (nil when the screen did not
    /// change and a local model gets only the list of its controls), words about the screen (that
    /// list), and anything the owner said while the model worked.
    case results([ToolResult], image: Data?, screenNote: String = "", ownerWords: [String] = [])

    package var hasImage: Bool {
        switch self {
        case .request: true
        case .results(_, let image, _, _): image != nil
        case .reply: false
        }
    }
}

package struct AgentReply: Sendable {
    package let text: String
    package let calls: [ToolCall]
    package let providerContent: Data?
    /// The provider paused a long turn of its own tools (web search); send everything back to
    /// let it go on.
    package var paused = false
    /// The reply ran into its length limit (Anthropic's `max_tokens`, chat's `length`): what it
    /// was writing last is cut off, so it is never taken as a whole answer.
    package var truncated = false
    /// Tool calls left out of the reply because their arguments were cut off or were not JSON.
    /// They were never acted on, and they are not sent back to the model.
    package var droppedCalls = 0

    package init(text: String, calls: [ToolCall], providerContent: Data?, paused: Bool = false,
                 truncated: Bool = false, droppedCalls: Int = 0) {
        self.text = text
        self.calls = calls
        self.providerContent = providerContent
        self.paused = paused
        self.truncated = truncated
        self.droppedCalls = droppedCalls
    }
}

/// A step's stream ended before the provider said the reply was complete (no `message_stop`,
/// no `[DONE]` or finish reason): the connection closed part way.
package enum StepProblem: Error, LocalizedError {
    case cutOff

    package var errorDescription: String? { "The model\u{2019}s reply was cut off." }
}

/// What a streamed step reports while the model writes, so Wingsuit can act on a tool call as
/// soon as it is whole and show words as they come, instead of waiting for the whole reply.
package enum StepEvent: Sendable {
    /// The first bytes of the reply arrived.
    case firstByte
    /// The reply's words so far (all of them, not only the newest piece).
    case text(String)
    /// A tool call has begun; its arguments follow.
    case callOpened(name: String)
    /// A tool call's arguments so far, as JSON that may be cut off part way.
    case callArguments(name: String, json: String)
    /// A tool call is complete and can be acted on.
    case callClosed(ToolCall)
    /// The whole reply, last.
    case finished(AgentReply)
}

/// What went wrong with a request to a model, in words the owner reads.
package enum ModelError: Error, LocalizedError, Equatable {
    /// The provider answered with an error. The text is the provider's own.
    case provider(status: Int, message: String)
    /// The model declined the request.
    case declined(String)
    case unreachable(String)
    case unreadable

    package var contextFull: Bool {
        guard case let .provider(status, message) = self, [400, 413, 422].contains(status) else { return false }
        let detail = message.lowercased()
        return ["context length", "context_length_exceeded", "context window", "maximum context",
                "prompt is too long", "too many input tokens", "exceeds the available context", "n_ctx"]
            .contains { detail.contains($0) }
    }

    package var errorDescription: String? {
        switch self {
        case .provider(let status, let message):
            switch status {
            case 401, 403: "That key wasn\u{2019}t accepted."
            case 404: "Not found there."
            case 429: "Too many requests right now. Try again soon."
            default: message.isEmpty ? "The provider returned an error (\(status))." : message
            }
        case .declined(let why): why.isEmpty ? "The model declined that request." : why
        case .unreachable: "Couldn\u{2019}t connect."
        case .unreadable: "Couldn\u{2019}t read the reply."
        }
    }
}
