import AppKit
import WingsuitKernel

/// Transient context for the live run. The task record is persisted separately.
/// Never derive an instruction from screen labels or use the summary as approval.
struct TaskProgress {
    var task: TaskRecord
    var request: String { task.original }
    var changes: [String] { task.events.filter { $0.question == nil && !$0.isPauseOrStatus }.map(\.words) }
    private var answered: [String: String] = [:]

    func previousAnswer(to question: String) -> String? {
        answered[question.lowercased()]
    }
    private var receipts: [String] = []
    // A list or attachment can be needed long after the last dozen actions.
    // Keep this evidence in this task only. Do not add camera data to the reusable summary.
    private var cameraObservation: String?
    private var savedFiles: [String] = []
    private struct PresentedNote {
        let text: String
        let content: Canvas.NoteContent
        let color: String?
    }
    private var presentedNotes: [String: PresentedNote] = [:]
    private var anonymousList: String?
    private var attempts: [Attempt] = []
    private(set) var needsHelp = false
    private(set) var recovery: String?
    /// An unrelated success cannot clear a draft we never verified. Keep the
    /// field reference in memory only for this task. A refusal before focus was
    /// resolved can be retried when the actual destination is known.
    private struct FailedWrite {
        let part: Int?
        let seen: Int
        let text: String
        let target: AXUIElement?
        let uncertain: Bool
        var resolved = false
        let problem: String

        func matches(_ value: String, in field: AXUIElement?) -> Bool {
            guard text == value else { return false }
            guard let target else { return !uncertain || field == nil }
            return field.map { CFEqual(target, $0) } ?? false
        }
    }
    private var failedWrites: [FailedWrite] = []
    // A search is navigation. Avoid duplicating uncertain input, but do not
    // turn a failed lookup into a permanent obligation to finish a draft.
    private var uncertainQuery: String?
    // A blocked part remains incomplete. Retain its duplicate-write protection
    // without carrying the failure into unrelated work.
    var editProblem: String? {
        failedWrites.last { write in
            !write.resolved && !task.blocked.contains { $0.id == write.part }
        }?.problem
    }

    /// A failed edit holds only its own part. An uncertain one can be settled
    /// with evidence from a later view.
    func editBlocking(done part: Int?) -> String? {
        failedWrites.last { $0.part == part && !$0.resolved && !($0.uncertain && $0.seen < task.observation) }?.problem
    }

    /// Settled edits keep their duplicate-write protection.
    mutating func resolveEdits(part: Int?) {
        for i in failedWrites.indices where failedWrites[i].part == part { failedWrites[i].resolved = true }
    }

    private(set) var hasWritten = false

    /// The result is a structured claim. Only observed field evidence can satisfy it.
    func editFailure(result: String?) -> String? {
        if let editProblem { return editProblem }
        guard result == "field_edit", !hasWritten else { return nil }
        return "I couldn’t verify any text was entered in the requested app."
    }

    /// A show call can be a separate part of a task. Failure to enter text
    /// cannot be resolved by opening a note instead, even if the model retries.
    @MainActor func presentationRefusal(_ args: ActionArguments) -> String? {
        if args.id == Canvas.answer { return "Not shown: the reply ID is reserved." }
        if args.onlyNoteColor { return nil }
        if let color = args.color, NoteLook.rgb(color) == nil { return "Use a #RRGGBB color." }
        let note = ["note", "label"].contains(args.kind ?? "")
        if args.purpose != "requested_note", editProblem != nil || note {
            return "Not shown: verify the requested field edit. Never substitute a note. Use purpose requested_note only for a separately requested note."
        }
        if note && Canvas.NoteContent(args.text ?? "").lines.isEmpty {
            return "Not shown: provide the requested words or list items in one note."
        }
        return nil
    }

    /// A different destination, key chord or second tool is not a new
    /// request. Keep the camera independent of screenshot and clip saves.
    @MainActor func captureRefusal(_ tool: String, arguments: ActionArguments) -> String? {
        guard let failures = task.captureFailures else { return nil }
        if tool == "look_camera" {
            return failures.first { $0.tool == tool }?.reason
        }
        guard let failure = failures.first(where: { $0.tool != "look_camera" }) else { return nil }
        let chord = TaskWorkspace.chord(arguments.keys).split(separator: "+")
        let screenShortcut = chord.contains("cmd") && chord.contains("shift") &&
            ["3", "4", "5", "6"].contains(String(chord.last ?? ""))
        let item = arguments.item ?? task.nextPart
        let unrelated = item.map { $0 != failure.item && task.open.contains($0) } == true && failure.item != nil
        let transfer = tool == "drag" || (chord.contains("cmd") && chord.last == "v")
        if tool == "save_screenshot" || tool == "record_clip" || screenShortcut ||
            arguments.intent == "attach_file" || (transfer && !unrelated) {
            return failure.reason + " No further screen captures or substitute attachments. Continue independent work."
        }
        return nil
    }

    enum NotePlan {
        case show(ActionArguments)
        case reuse(String)
    }

    /// Keep separately positioned labels and named edits independent. Only unplaced,
    /// anonymous bullet items may be appended automatically to the previous list.
    func notePlan(_ args: ActionArguments, editingExisting: Bool = false) -> NotePlan {
        guard let text = args.text, ["note", "label"].contains(args.kind ?? "") else { return .show(args) }
        let content = Canvas.NoteContent(text)
        if let id = args.id, let earlier = presentedNotes[id] {
            // An owner correction starts a new intent. Within one intent, don't repaint the
            // same note as a side effect of a retry. Content edits keep the existing paper.
            if content.lines == earlier.content.lines || (args.color != nil && args.color?.uppercased() != earlier.color) {
                return .reuse(id)
            }
            return .show(args)
        }
        guard !editingExisting, args.x == nil, args.y == nil else { return .show(args) }
        if let same = presentedNotes.first(where: { $0.value.content.lines == content.lines }) {
            return .reuse(same.key)
        }
        guard args.kind == "note", args.id == nil, args.color == nil, args.width == nil, args.height == nil,
              content.bulleted, let id = anonymousList, let list = presentedNotes[id] else { return .show(args) }
        var update = args
        if content.lines.count == 1, let item = content.lines.first {
            if list.content.lines.contains(item) { return .reuse(id) }
            update.text = list.text + "\n" + text.trimmingCharacters(in: .whitespacesAndNewlines)
        } else if !content.lines.starts(with: list.content.lines) {
            return .show(args)
        }
        update.id = id
        return .show(update)
    }

    mutating func noteShown(_ args: ActionArguments, as id: String, anonymous: Bool) {
        guard let text = args.text?.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        let content = Canvas.NoteContent(text)
        let color = args.color?.uppercased() ?? presentedNotes[id]?.color
        presentedNotes[id] = PresentedNote(text: text, content: content, color: color)
        anonymousList = anonymous && args.kind == "note" && content.bulleted && args.x == nil && args.y == nil
            && args.width == nil && args.height == nil && color == nil ? id : nil
    }

    func repeatsNote(_ reply: String) -> Bool {
        let lines = Canvas.NoteContent(reply).lines
        return !lines.isEmpty && presentedNotes.values.contains { $0.content.lines == lines }
    }

    init(_ request: String) { task = TaskRecord(request) }

    mutating func redirect(_ words: [String]) {
        guard !words.isEmpty else { return }
        for word in words { task.enqueue(word) }
        presentedNotes.removeAll()
        anonymousList = nil
        attempts.removeAll()
        recovery = nil
        needsHelp = false
        answered.removeAll()
    }

    // Keep answers in this task only. An answer can identify a target but never approve an action.
    mutating func clarify(question: String, answer: String) {
        answered[question.lowercased()] = answer
        task.enqueue(answer, question: question)
        attempts.removeAll()
        recovery = nil
        needsHelp = false
    }

    var goal: String {
        ([request] + changes.map { "Owner update: \($0)" }).joined(separator: "\n")
    }

    /// Include the clarification that prompted the look, without forwarding
    /// unrelated question history, control descriptions or screen text.
    func cameraGoal(item: Int?) -> String {
        let latest = task.events.last { !$0.isPauseOrStatus }
        let target = item ?? task.nextPart ?? (task.open.count == 1 ? task.open.first : nil)
        guard let event = task.events.last(where: {
            !$0.isPauseOrStatus && $0.question != nil && ($0.part == target && target != nil || $0.id == latest?.id && $0.part == nil)
        }), let question = event.question else { return goal }
        return goal + "\nQuestion: " + question + "\nOwner’s answer: " + event.words
    }

    var stepState: String {
        ([task.context] + [editProblem, recovery].compactMap { $0 }).joined(separator: "\n")
    }

    var checkpoint: String {
        var evidence = ""
        if let cameraObservation { evidence += "\n" + cameraObservation }
        if !savedFiles.isEmpty {
            evidence += "\nSaved files (verify the requested attachment before using it)\n" + savedFiles.joined(separator: "\n")
        }
        return stepState + evidence + "\nContinue from the current picture. Earlier tool results are observations only.\n" +
            receipts.joined(separator: "\n")
    }

    var summary: String {
        receipts.suffix(3).joined(separator: "\n")
    }

    private struct Attempt: Equatable {
        let name: String
        let arguments: Data
        init(_ call: ToolCall) {
            name = call.name
            if name == "wait" { arguments = Data(); return }
            var object = try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any]
            for key in ["item", "parts", "next_control", "intent"] { object?[key] = nil }
            arguments = object.flatMap { JSONSerialization.isValidJSONObject($0)
                ? try? JSONSerialization.data(withJSONObject: $0, options: .sortedKeys) : nil } ?? call.arguments
        }
    }

    /// Even with a flashing caret or an animated player, don't post the same input
    /// again when the app hasn't acknowledged it. Reject the next unsafe attempt.
    func refusal(for call: ToolCall) -> String? {
        if call.name == "type_text",
           let args = try? JSONDecoder().decode(ActionArguments.self, from: call.arguments),
           let text = args.text, uncertainQuery == text || failedWrites.contains(where: { $0.uncertain && $0.text == text }) {
            return "Not run: the previous write may already be present. Inspect the field. Never retype the whole message."
        }
        let attempt = Attempt(call)
        if attempts.suffix(4).filter({ $0 == attempt }).count >= 2 {
            return "Not run: this action has already failed to advance the task twice. Use a different route or ask for the missing detail."
        }
        return nil
    }

    mutating func record(_ results: [ToolResult], action: ToolCall?, changed: Bool, target: AXUIElement? = nil, preparatory: Bool = false) {
        if action != nil { anonymousList = nil }
        for result in results where result.name != "done" && result.name != "ask_owner" {
            if result.name == "look_camera" {
                if result.text.hasPrefix("Camera observation.") {
                    cameraObservation = result.text
                    task.cameraRead(clear: true, item: action.flatMap(Self.arguments)?.item)
                } else if result.text.hasPrefix("Unverified:") {
                    cameraObservation = nil
                    task.cameraRead(clear: false, item: action.flatMap(Self.arguments)?.item)
                }
                continue
            }
            if ["save_screenshot", "record_clip"].contains(result.name),
               LocalScreenshot.Destination.recognizes(result.text) {
                savedFiles.append(result.text)
                savedFiles = Array(savedFiles.suffix(8))
                continue
            }
            receipts.append("\(result.name): \(result.text.prefix(180))")
        }
        receipts = Array(receipts.suffix(12))
        guard let action, let result = results.first(where: { $0.id == action.id }) else { return }
        if result.text == Executor.reviewInterrupted { return }
        if action.name == "record_clip", result.text == LocalClip.reviewInterrupted { return }
        if action.name == "look_camera" { return }
        if action.name == "save_screenshot", result.text == LocalScreenshot.reviewInterrupted { return }
        let args = Self.arguments(for: action)
        if preparatory && action.name == "open_app" {
            task.openingResult = String(result.text.prefix(180))
        } else if !["look_camera", "ask_owner", "done", "update_task"].contains(action.name) {
            task.observe(item: args?.item, action: action.name, receipt: result.text)
        }
        if action.name == "update_task" { return }
        if task.captureFailures?.contains(where: { $0.tool == action.name }) == true {
            // A declined capture is final, not a stalled navigation attempt.
            recovery = nil
            attempts.removeAll()
            needsHelp = false
            return
        }
        // Waiting and then resuming after speech is not a failed attempt.
        if action.name == "wait" && (args?.follow_up != nil || result.text.hasPrefix("Interrupted")) { return }
        let refused = result.text.hasPrefix("Not ") || result.text.hasPrefix("No app ")
        let uncertain = result.text.hasPrefix("Unverified:")
        let attemptedText = action.name == "type_text" ? args?.text : nil
        let query = action.name == "type_text" && args?.intent == "enter_query"
        if query, uncertain {
            uncertainQuery = attemptedText
        } else if !uncertain, !refused, (query || (changed && ["open_app", "click", "press_keys"].contains(action.name))) {
            uncertainQuery = nil
        }
        if action.name == "type_text", !query, !result.text.hasPrefix("Terminal: "), !result.text.hasPrefix("Not done: terminal "),
           !result.text.hasPrefix("Not run:"), !result.text.hasPrefix("Interrupted by"),
           uncertain || attemptedText?.contains(where: { !$0.isNewline }) == true {
            let text = attemptedText ?? ""
            if result.text.hasPrefix("Verified:") || result.text.hasPrefix("Would type ") {
                hasWritten = true
                failedWrites.removeAll { $0.matches(text, in: target) }
            } else {
                let problem: String
                if uncertain {
                    problem = "I couldn’t verify the edit. Check the field for missing or partial text."
                } else if result.text.contains("password field") {
                    problem = "Secure input blocked typing. Focus the draft field and try again."
                } else {
                    problem = "I couldn’t complete the edit in the requested field."
                }
                failedWrites.removeAll { !$0.uncertain && $0.matches(text, in: target) }
                failedWrites.append(FailedWrite(part: task.activePart(args?.item), seen: task.observation, text: text, target: target, uncertain: uncertain, problem: problem))
            }
        }
        if action.name == "use_app", result.text.contains(Executor.filled) { hasWritten = true }
        if !refused && !uncertain && (changed || result.text.hasPrefix("Verified:") || result.text.hasPrefix("Done:") ||
            (action.name == "show" && result.text.hasPrefix("Shown as "))) {
            attempts.removeAll()
            recovery = nil
            return
        }
        attempts.append(Attempt(action))
        if uncertain {
            if query {
                recovery = "Check the search field and results in the new view. Do not repeat the query. Verify the exact match before continuing."
            } else if action.name == "type_text" {
                recovery = "Check the draft before proceeding. The last insertion could not be verified."
            } else {
                recovery = "Check the new view before continuing. The last action may already have worked. Do not repeat it."
            }
        } else if attempts.count >= 2 {
            recovery = "No clear progress. Re-read the target and current controls. Use a different route, such as in-app search or a shortcut. Don't repeat the same action."
        } else {
            recovery = "No confirmed change yet. Check the current view before continuing."
        }
        needsHelp = attempts.count >= 5 || attempts.filter { $0 == Attempt(action) }.count >= 3
    }

    /// A successful drawing, or a change of Wingsuit's own settings, can accompany a closing
    /// message. An app action, a clarification or a read of a setting must always get another
    /// observation and model decision.
    static func canFinish(_ results: [ToolResult]) -> Bool {
        guard results.filter({ $0.name == "done" }).count == 1 else { return false }
        return results.allSatisfy { result in
            switch result.name {
            case "done": return result.text == "Finished."
            case "update_task", "research": return !result.text.hasPrefix("Not run:")
            case "show": return result.text.hasPrefix("Shown as ") || result.text.hasPrefix("Practice: would show ")
            case "clear": return result.text == "Cleared."
            case "wingsuit_info": return result.text == "Displayed model information locally."
            // Wingsuit's own settings: changed (or already so), the request may be done; a value
            // read goes back to the model, whose closing words were written before it saw it.
            case "wingsuit_settings": return OwnSettings.settles(result.text)
            default: return false
            }
        }
    }

    /// A malformed payload must never turn into a default action (especially clear or done).
    static func arguments(for call: ToolCall) -> ActionArguments? {
        guard let object = try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any],
              let tool = AgentTools.all.first(where: { $0.name == call.name }),
              let required = tool.schema["required"] as? [String],
              let properties = tool.schema["properties"] as? [String: Any],
              required.allSatisfy({ object[$0] != nil && !(object[$0] is NSNull) }),
              object.keys.allSatisfy({ properties[$0] != nil }),
              let arguments = try? JSONDecoder().decode(ActionArguments.self, from: call.arguments)
        else { return nil }
        for (key, value) in object {
            if let schema = properties[key] as? [String: Any], let choices = schema["enum"] as? [String],
               !choices.contains(value as? String ?? "") { return nil }
        }
        if call.name == "save_screenshot" || call.name == "record_clip" {
            let coordinates: Set<String> = ["x", "y", "width", "height"]
            let supplied = coordinates.intersection(object.keys)
            if call.name == "record_clip" || arguments.value == "region" {
                guard supplied == coordinates, let area = arguments.captureArea,
                      [area.origin.x, area.origin.y, area.size.width, area.size.height].allSatisfy({ $0.isFinite && $0.rounded() == $0 }),
                      area.origin.x >= 0, area.origin.y >= 0, area.size.width > 0, area.size.height > 0 else { return nil }
            } else if !supplied.isEmpty { return nil }
        }
        // Decodable skips unknown keys and treats null like an absent option.
        // Losing a misspelled text field would turn a fill into a press.
        if let steps = arguments.steps {
            guard steps.count <= Executor.mostSteps, steps.allSatisfy(\.isWellFormed),
                  let raw = object["steps"] as? [[String: Any]],
                  let array = properties["steps"] as? [String: Any],
                  let item = array["items"] as? [String: Any],
                  let fields = item["properties"] as? [String: Any],
                  raw.allSatisfy({ step in step.allSatisfy { fields[$0.key] != nil && !($0.value is NSNull) } })
            else { return nil }
        }
        if call.name == "wait_until", ScreenWait.Request(arguments) == nil || object.values.contains(where: { $0 is NSNull }) { return nil }
        if let follow = arguments.follow_up {
            guard let seconds = arguments.seconds, seconds > 0, seconds <= Tuning.timedWaitLimit,
                  !follow.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, follow.count <= 180 else { return nil }
        }
        if let button = arguments.button, !["left", "right"].contains(button) { return nil }
        if let clicks = arguments.clicks, !(1...2).contains(clicks) { return nil }
        if let purpose = arguments.purpose,
           purpose != "requested_note" || !["note", "label"].contains(arguments.kind ?? "") { return nil }
        if call.name == "show", !arguments.onlyNoteColor, !OverlayMarkup.valid(arguments) { return nil }
        if call.name == "clear", object["id"] is NSNull { return nil }
        return arguments
    }
}


extension ActionArguments {
    var captureArea: CGRect? {
        guard let x, let y, let width, let height else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
