import Foundation
import WingsuitKernel

extension LocalDriver {
    enum Verification: String, Sendable { case confirmed, unexpected, unavailable }

    /// The checker may report only an observation. Its wire format contains
    /// structural changes, never the owner's request, labels, images or values.
    struct Check: Sendable {
        static let tool = "report_effect"
        static var schema: [String: Any] {
            let outcome = ["type": "string", "enum": ["observed", "unexpected"]] as [String: Any]
            let parameters: [String: Any] = [
                "type": "object", "required": ["outcome"], "additionalProperties": false,
                "properties": ["outcome": outcome]
            ]
            return ["type": "function", "function": [
                "name": tool, "description": "Report the observed navigation effect only.", "parameters": parameters
            ]]
        }

        let client: ModelClient
        let turns: [AgentTurn]
        let supported: Bool
        let prompt = """
        Check one navigation action. Report observed only if the requested app opened in front, or a click changed \
        focus or revealed new controls. Changed pixels alone are insufficient. If an expected next control is missing, \
        a new risky control appeared, or evidence conflicts, report unexpected. Call report_effect once. /no_think
        """

        func verdict(from events: AsyncThrowingStream<StepEvent, Error>,
                     timeout: Duration = .seconds(3)) async -> Verification {
            guard let reply = await LocalDriver.completeReply(from: events, timeout: timeout),
                  reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let call = reply.calls.first, call.name == Self.tool,
                  let fields = try? JSONDecoder().decode([String: String].self, from: call.arguments),
                  fields.count == 1, let outcome = fields["outcome"] else { return .unavailable }
            switch outcome {
            case "observed": return supported ? .confirmed : .unexpected
            case "unexpected": return .unexpected
            default: return .unavailable
            }
        }
    }

    /// The executor must have verified the previous navigation target and
    /// exact receipt. No text, key, confirmation, unknown click or partial
    /// execution is eligible, even if the viewport changed substantially.
    @MainActor
    static func verification(using pair: FastModel?, action: ToolCall, result: ToolResult,
                             before: [Executor.Mark], after: [Executor.Mark], changed: Bool,
                             navigationLabel: String?, verifiedFront: Bool, nextControl: String? = nil) -> Check? {
        guard !Task.isCancelled, changed, verifiedFront, result.id == action.id, result.name == action.name,
              let label = navigationLabel, !label.isEmpty, let pair else { return nil }
        let opened: Bool
        switch action.name {
        case "open_app":
            guard result.text == "Clicked \(label) in the Dock; it is open and in front." else { return nil }
            opened = true
        case "click":
            guard result.text == "Clicked “\(label)”.",
                  let args = TaskProgress.arguments(for: action), (args.clicks ?? 1) == 1,
                  (args.button ?? "left") == "left", let x = args.x, let y = args.y,
                  let last = before.first(where: { $0.label == label && $0.center == CGPoint(x: x, y: y) }),
                  last.identity != nil, before.filter({ $0.label == label }).count == 1,
                  last.navigates, ConsequenceGate.combined(.navigation, effect: args.effect) == .navigation
            else { return nil }
            opened = false
        default: return nil
        }

        func existing(_ mark: Executor.Mark) -> Executor.Mark? {
            before.first { $0.identity != nil && $0.identity == mark.identity && $0.role == mark.role && $0.label == mark.label }
        }
        let introduced = after.filter { $0.identity != nil && existing($0) == nil }
        let gainedFocus = after.contains { $0.identity != nil && $0.focused && existing($0)?.focused != true }
        let risk = introduced.contains {
            guard ["button", "link", "menu button", "pop-up menu"].contains($0.role) else { return false }
            return !$0.navigates
        }
        let destination = nextControl.map { name in
            let matches = after.filter { $0.label.lowercased() == name.lowercased() }
            guard matches.count == 1, let item = matches.first, item.identity != nil, item.role == "button",
                  after.filter({ $0.center == item.center }).count == 1 else { return false }
            return item.navigates
        }
        let expected = destination.map { $0 ? "present" : "missing" } ?? "unspecified"
        let note = """
        Action: \(opened ? "open app" : "click"). Front target verified. View changed.
        Focus gained: \(gainedFocus). New controls: \(introduced.count). New risk: \(risk). Expected next control: \(expected).
        """
        let supported = !risk && destination != false && (opened || gainedFocus || !introduced.isEmpty)
        let client = pair.client(tools: [Check.tool])
        return Check(client: client, turns: [.results([], image: nil, screenNote: note, ownerWords: [])], supported: supported)
    }
}
