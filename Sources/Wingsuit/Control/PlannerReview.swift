import Foundation
import WingsuitKernel

/// A constrained local proposal about a single immutable owner event. It has no screen,
/// credentials, desktop tools, authority to finish work or path to an approval.
/// Subsequent speech can queue behind it without restarting this inference.
struct PlannerReview {
    static let prompt = """
    Choose exactly one update_task call for the latest request. No text.
    An additional task or polite request to do another action is add. A replacement, correction or continuation of a sentence is change. A request only for progress on this task is status. A question needing context, answer, pause, or cancellation is defer.
    Example: existing item 1 is print a map. 'Make it a larger map instead' is change, item 1. 'Also save a PDF' is add. 'Hold on' is defer. No action is being approved. /no_think
    """
    var instructions: String {
        guard client.briefReview else { return Self.prompt }
        return """
        Classify ONLY this event. Call update_task exactly once, with the displayed event number.
        answer = a reply supplying the information requested in the outstanding question. Omit item. Never approval.
        status = only asking about the current task or its progress. Omit item.
        add = a distinct additional task, including a polite request or a new question. Omit item.
        change = correct or continue an existing unfinished item. Include that item's number.
        defer = needs context, unclear, stop, pause, or approval. No other tool or text.
        Example: "Could you also close the window?" is add. "No, the second recipient" is change. /no_think
        """
    }

    static var schema: [String: Any] { schema(["add", "change", "status", "defer"]) }
    static var plannerSchema: [String: Any] { schema(["answer", "add", "change", "status", "defer"]) }
    private static func schema(_ choices: [String]) -> [String: Any] {
        let properties: [String: Any] = [
            "operation": ["type": "string", "enum": choices] as [String: Any],
            "event": ["type": "integer"],
            "item": ["type": "integer", "description": "The existing item number for change."]
        ]
        let parameters: [String: Any] = ["type": "object", "properties": properties,
                                         "required": ["operation", "event"], "additionalProperties": false]
        return ["type": "function", "function": ["name": "update_task", "parameters": parameters,
            "description": "Record the intent of an owner update."] as [String: Any]]
    }

    let event: TaskRecord.Event
    private let editable: Set<Int>
    private let onlyItem: Int?
    let client: ModelClient
    let turns: [AgentTurn]

    init?(_ task: TaskRecord, planner: ModelClient, driver: String, attempted: Int?, usingPlanner: Bool = false) {
        guard planner.choice.provider.onDevice, planner.key == nil, task.cameraUnclear != true,
              (usingPlanner ? LMStudio.StepEffort.loaded(planner.choice) != nil
                            : LocalDriver.valid(driver) && driver != planner.choice.model),
              let pending = task.pending,
              pending.id != attempted, usingPlanner || pending.question == nil, task.phase == .running else { return nil }
        let parts = task.parts.map { "Item \($0.id) [\($0.status.rawValue)] " + $0.text }
        var context = (parts + task.events.compactMap { past in
            past.intent == .answer ? "Previous answer: " + past.words : nil
        }).joined(separator: "\n")
        if let question = pending.question {
            context += "\nOutstanding question (context only): " + question
        }
        guard context.utf8.count + pending.words.utf8.count < 8000 else { return nil }
        event = pending
        // Never let a small model revise a timer, reopen completed work, or
        // discard evidence. The planner reconciles these with the full context.
        onlyItem = task.parts.count == 1 ? task.parts.first?.id : nil
        editable = Set(task.parts.filter {
            $0.status == .todo && $0.deadline == nil && $0.observation == nil && $0.evidence == nil
        }.map(\.id))
        var model = planner
        if usingPlanner { model.briefReview = true }
        else { model.choice.model = driver }
        guard model.choice.isConfigured else { return nil }
        model.allowedTools = ["update_task"]
        model.webSearch = false
        client = model
        turns = [.results([], image: nil, screenNote: context + "\nClassify event \(pending.id).",
                          ownerWords: [pending.words])]
    }

    func proposal(_ events: AsyncThrowingStream<StepEvent, Error>, timeout: Duration = .seconds(2)) async -> ToolCall? {
        guard let reply = await LocalDriver.completeReply(from: events, timeout: timeout),
              reply.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let call = reply.calls.first, call.name == "update_task",
              let object = try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any],
              object.keys.allSatisfy({ ["operation", "item", "event"].contains($0) }),
              let arguments = TaskProgress.arguments(for: call), arguments.event == event.id,
              let operation = arguments.operation else { return nil }
        // Declines, information, lifecycle changes and ambiguous targets go to
        // the planner. No authority to answer a question or to stop work here.
        switch operation {
        case "answer":
            guard client.briefReview, event.question != nil, arguments.item == nil else { return nil }
        case "status":
            guard event.question == nil, arguments.item == nil else { return nil }
        case "change":
            guard let item = arguments.item ?? onlyItem, editable.contains(item) else { return nil }
        case "add":
            guard arguments.item == nil else { return nil }
        default: return nil
        }
        return ToolCall(id: "review-\(event.id)", name: call.name, arguments: call.arguments)
    }
}
