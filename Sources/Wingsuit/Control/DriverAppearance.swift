import Foundation
import WingsuitKernel

extension LocalDriver {
    /// Text-only helpers share a cancellable request and validated dispatch path.
    @MainActor protocol Proposal: AnyObject {
        var client: ModelClient { get }
        var turns: [AgentTurn] { get }
        var prompt: String { get }
        func proposal(from events: AsyncThrowingStream<StepEvent, Error>, timeout: Duration) async -> [ToolCall]?
    }

    /// Can nominate one visible composer design. The runner still applies it via
    /// OwnSettings and checks the actual value before crediting the change.
    @MainActor final class Appearance: Proposal {
        nonisolated static let tool = "composer_appearance"
        // Separate one-field classifications with the same wire tool name.
        // The intent check receives only the original request, never the style answer.
        nonisolated static let intentKey = "composer_appearance_intent"
        nonisolated static var schema: [String: Any] {
            schema(field: "style", choices: ComposerStyle.displayOrder.map { $0.title.lowercased() } + ["decline"],
                   description: "Propose a Wingsuit composer design or decline.")
        }
        nonisolated static var intentSchema: [String: Any] {
            schema(field: "intent", choices: ["multiple", "single", "decline"],
                   description: "Does the user only want to change the design?")
        }
        private nonisolated static func schema(field: String, choices: [String], description: String) -> [String: Any] {
            let value: [String: Any] = ["type": "string", "enum": choices]
            let parameters: [String: Any] = ["type": "object", "required": [field],
                "properties": [field: value], "additionalProperties": false]
            return ["type": "function", "function": [
                "name": tool, "description": description, "parameters": parameters
            ]]
        }

        let styleClient: ModelClient
        let client: ModelClient
        let turns: [AgentTurn]
        let stylePrompt = """
        Call composer_appearance exactly once, no text. Choose a named style only for a single direct request to change Wingsuit's design, polite requests count. When the user wants more than one action, always choose decline even if a style is named. Decline negation, quoted words, questions about a style, microphone controls, position, search fields and uncertainty.
        'Switch to the winged notch' calls composer_appearance(style="notch"). 'Switch to Bar then open the browser' calls composer_appearance(style="decline"). 'Also make a list and use Mic' calls composer_appearance(style="decline"). /no_think
        """
        let prompt = """
        Call composer_appearance once. Look for any other action requested besides changing the Wingsuit composer design. If so, choose multiple. Otherwise choose single for a direct request to change the design and decline for all other requests, including negated or informational ones. No text. /no_think
        """
        private let target: ComposerStyle
        private enum Phase { case style, intent, finished }
        private var phase = Phase.style

        init?(planner: ModelChoice, model: String, task: TaskRecord, pointing: Bool = false) {
            guard !Task.isCancelled, !pointing, planner.provider.onDevice, planner.isConfigured,
                  LocalDriver.valid(model), model != planner.model, task.phase == .running,
                  task.events.isEmpty, task.observation <= 1, task.research == nil, task.openingResult == nil,
                  task.parts.count == 1, task.parts.first == TaskRecord.Part(id: 1, text: task.original),
                  LocalDriver.eligible(task.original), task.original.utf8.count <= 160 else { return nil }
            // Ground the target in the actual Settings labels. The model judges
            // intent. A label alone never authorizes any change.
            let names = Set(task.original.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init))
            let matches = ComposerStyle.displayOrder.filter { names.contains($0.title.lowercased()) }
            guard matches.count == 1, let match = matches.first else { return nil }
            var host = planner
            host.model = model
            guard host.isConfigured else { return nil }
            target = match
            styleClient = ModelClient(choice: host, key: nil, webSearch: false, allowedTools: [Self.tool])
            client = ModelClient(choice: host, key: nil, webSearch: false, allowedTools: [Self.intentKey])
            turns = [.results([], image: nil, screenNote: "Wingsuit composer designs: " +
                ComposerStyle.displayOrder.map(\.title).joined(separator: ", "), ownerWords: [task.original])]
        }

        private func matches(_ expected: [String: String], from events: AsyncThrowingStream<StepEvent, Error>,
                             timeout: Duration) async -> Bool {
            guard let reply = await LocalDriver.completeReply(from: events, timeout: min(timeout, .seconds(2))),
                  !Task.isCancelled, reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let call = reply.calls.first, call.name == Self.tool, call.arguments.count < 256,
                  let fields = try? JSONDecoder().decode([String: String].self, from: call.arguments) else { return false }
            return fields == expected
        }

        func acceptStyle(from events: AsyncThrowingStream<StepEvent, Error>) async -> Bool {
            guard phase == .style, !Task.isCancelled else { return false }
            phase = .finished
            guard await matches(["style": target.title.lowercased()], from: events, timeout: .seconds(2)) else { return false }
            phase = .intent
            return true
        }

        func proposal(from events: AsyncThrowingStream<StepEvent, Error>, timeout: Duration) async -> [ToolCall]? {
            guard phase == .intent, !Task.isCancelled else { return nil }
            phase = .finished
            guard await matches(["intent": "single"], from: events, timeout: timeout) else { return nil }
            let update = ["setting": OwnSetting.composerStyle.rawValue, "value": target.choice]
            guard let data = try? JSONEncoder().encode(update) else { return nil }
            return [ToolCall(id: "appearance", name: "wingsuit_settings", arguments: data)]
        }
    }
}

extension LocalDriver.NaturalNote: LocalDriver.Proposal {}

extension LocalDriver.Proposal {
    func proposal(from events: AsyncThrowingStream<StepEvent, Error>) async -> [ToolCall]? {
        await proposal(from: events, timeout: .seconds(4))
    }
}
