import Foundation
import WingsuitKernel

/// The durable part of one run. No credentials, approvals, AX handles, captured
/// images or pending input events survive a pause. Resuming starts with a new look.
struct TaskRecord: Codable, Equatable, Identifiable {
    enum Phase: String, Codable { case running, paused, stopped, finished }
    enum Status: String, Codable { case todo, doing, done, blocked }
    enum Intent: String, Codable { case add, change, answer, status, pause, stop }
    struct Part: Codable, Equatable, Identifiable {
        let id: Int
        var text: String
        var status: Status = .todo
        var observation: String?
        var verified: Bool?
        /// The view on which its last action ran without a confirmed result.
        var uncertainView: Int?
        var lastTool: String?
        var evidence: String?
        var deadline: Date?
        /// The owner task this planner reminder belongs to. Older recordings lack this link.
        var sourcePart: Int?
        /// An edited reminder still answers to the original follow-up label on retry.
        var scheduledLabel: String?
        var closed: Bool {
            (status == .done || status == .blocked) && evidence?.isEmpty == false
        }

        func matchesReminder(_ label: String) -> Bool {
            !closed && deadline != nil && (text == label || scheduledLabel == label)
        }
    }
    struct Event: Codable, Equatable, Identifiable {
        let id: Int
        let words: String
        var question: String?
        var intent: Intent?
        var part: Int?

        /// Keep the event and its number across a resume. A pause or a progress
        /// question changes neither what the owner wants nor how to verify it.
        var isPauseOrStatus: Bool { intent == .pause || intent == .status }
    }

    var id = UUID()
    var updated = Date()
    var phase: Phase = .running
    var model = ""
    var research: Research?
    /// Preparatory navigation is useful context, never proof of the requested outcome.
    var openingResult: String?
    /// Persist use, never a permission or the captured content. A resumed
    /// task has the same budget even if the process exited mid-capture.
    var cameraRequested: Bool?
    var lastCameraEvent: Int?
    var cameraUnclear: Bool?
    var unclearItem: Int?
    var clipRequested: Bool?
    /// A failed capture is binding through a resume. No image, path, or
    /// approval is kept here. One failure per medium, independent of scope.
    struct CaptureFailure: Codable, Equatable {
        let tool: String
        let reason: String
        let item: Int?
    }
    private(set) var captureFailures: [CaptureFailure]?
    let original: String
    private(set) var parts: [Part]
    private(set) var events: [Event] = []
    // Optional for saved tasks from builds that did not distinguish plans.
    private(set) var ordered: Bool?
    // An early event can establish order within its own words without
    // supplying boundaries for the original request. Keep that distinction
    // through restarts, but never infer it for an older saved plan.
    private var originalUnplanned: Bool?
    // A correction resets the item's status and receipt. Remember whether
    // splitting was safe *before* that reset, including across a restart.
    private var correctionsBeforeWork: Bool?
    private(set) var observation = 0
    var pending: Event? { events.first { $0.intent == nil } }
    var complete: Bool { pending == nil && !parts.isEmpty && parts.allSatisfy(\.closed) }
    var blocked: [Part] { parts.filter { $0.status == .blocked } }
    var resumable: Bool { phase == .paused || phase == .running }
    var open: [Int] { parts.filter { !$0.closed }.map(\.id) }

    init(_ request: String) {
        original = request
        parts = [Part(id: 1, text: request)]
    }

    mutating func enqueue(_ words: String, question: String? = nil) {
        events.append(Event(id: events.count + 1, words: words, question: question))
    }

    /// Recover only a response collected by ask_owner, never free speech, an approval
    /// or a later event. Explicit corrections and conflicting event IDs stay pending.
    mutating func retainAnswer(after skipped: [ToolCall]) -> Int? {
        guard let event = pending, event.question != nil, event.id == events.last?.id,
              phase == .running, !skipped.isEmpty else { return nil }
        for call in skipped {
            guard let args = TaskProgress.arguments(for: call) else { return nil }
            if call.name == "update_task" {
                guard args.event == nil || args.event == event.id,
                      args.operation == "answer" || args.operation == "doing" || args.operation == "plan" else { return nil }
            }
        }
        var reply = ActionArguments()
        reply.operation = "answer"
        reply.event = event.id
        _ = update(reply)
        return pending == nil ? event.id : nil
    }

    mutating func sawScreen() { observation += 1 }

    // Timed follow-ups keep their own deadline and can interrupt an ordered plan.
    // An action that ran without a confirmed result does not hold up later parts.
    var nextPart: Int? {
        guard ordered == true else { return nil }
        return parts.first { !$0.closed && $0.deadline == nil && $0.uncertainView == nil }?.id
    }

    func orderProblem(for id: Int) -> String? {
        guard let nextPart, nextPart != id,
              !parts.contains(where: { $0.id == id && !$0.closed && ($0.deadline != nil || $0.uncertainView != nil) }) else { return nil }
        return "Finish part \(nextPart) or record its blocker before moving on."
    }

    func activePart(_ item: Int?) -> Int? {
        let active = parts.filter { $0.status == .doing }.map(\.id)
        let doing = active.count == 1 ? active.first.flatMap { orderProblem(for: $0) == nil ? $0 : nil } : nil
        guard let id = item ?? doing ?? nextPart ?? (open.count == 1 ? open.first : nil),
              orderProblem(for: id) == nil, open.contains(id) else { return nil }
        return id
    }

    mutating func cameraRead(clear: Bool, item: Int?) {
        let id = activePart(item)
        if clear && unclearItem != nil && unclearItem != id { return }
        cameraUnclear = clear ? nil : true
        unclearItem = clear ? nil : id
    }

    mutating func failedCapture(tool: String, reason: String, item: Int?) {
        // The owner may have asked for several things in the same part. A
        // refusal cannot close it or let a later success erase the failure.
        let failure = CaptureFailure(tool: tool, reason: reason, item: activePart(item))
        captureFailures = (captureFailures ?? []) + [failure]
    }

    /// A single physical receipt is associated with the planner's selected part.
    /// It is not evidence of an entire multi-action outcome on its own.
    mutating func observe(item: Int?, action: String, receipt: String) {
        guard let id = activePart(item), let i = parts.firstIndex(where: { $0.id == id }) else { return }
        // A passive wait never verifies a previous failed or uncertain action.
        if (action == "wait" || action == "wait_until") && parts[i].verified == false { return }
        parts[i].status = .doing
        parts[i].lastTool = action
        parts[i].verified = StepReport.state(of: receipt, interrupted: false) == .done
        parts[i].uncertainView = receipt.hasPrefix("Unverified:") ? observation : nil
        parts[i].observation = "\(action) · " + String(receipt.prefix(160))
    }

    mutating func schedule(_ label: String, deadline: Moment, item: Int? = nil) -> Moment {
        // A repeated wait may name the reminder itself. Prefer its clock even
        // when another open task has a reminder with the same label.
        let selected = parts.first { $0.id == item && !$0.closed && $0.deadline != nil }
        let requested = selected?.sourcePart ?? item
        let work = parts.filter { !$0.closed && $0.deadline == nil }
        let source = work.first { $0.id == requested && orderProblem(for: $0.id) == nil }?.id
            ?? nextPart ?? work.first { $0.status == .doing }?.id ?? work.first?.id
        let existing = selected?.matchesReminder(label) == true ? selected :
            parts.first { $0.sourcePart == source && $0.matchesReminder(label) }
        if let due = existing?.deadline {
            return .now + .seconds(due.timeIntervalSinceNow)
        }
        parts.append(Part(id: parts.count + 1, text: label,
                          deadline: Date().addingTimeInterval((deadline - Moment.now).seconds), sourcePart: source))
        return deadline
    }

    /// A preflight correction must not lock a compound request into one item.
    /// Older corrected records have no proof that the prior item was untouched.
    private var canPlan: Bool {
        phase == .running && (ordered != true || originalUnplanned == true) && research == nil && captureFailures == nil &&
            (parts.first?.text == original || correctionsBeforeWork == true) &&
            parts.allSatisfy { $0.status == .todo && $0.observation == nil && $0.lastTool == nil &&
                $0.evidence == nil && $0.deadline == nil } &&
            events.allSatisfy { $0.intent == nil || $0.intent == .add || $0.intent == .answer || $0.isPauseOrStatus ||
                ($0.intent == .change && correctionsBeforeWork == true) }
    }

    /// The model supplies boundaries only. Every character comes from owner input.
    private static func split(_ source: String, at quotes: [String]) -> [String]? {
        guard (2...16).contains(quotes.count) else { return nil }
        var tail = source[...], start = source.startIndex
        var result = [String]()
        for (i, raw) in quotes.enumerated() {
            let prefix = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !prefix.isEmpty, let range = tail.range(of: prefix, options: .literal) else { return nil }
            if i > 0 {
                result.append(String(source[start..<range.lowerBound]))
                start = range.lowerBound
            }
            tail = source[range.upperBound...]
        }
        result.append(String(source[start...]))
        return result
    }

    /// A plan that was already being generated can partition the original request.
    /// Leave later events in order, with no permission to act or mark work done.
    mutating func acceptOriginalPlan(_ args: ActionArguments) -> String? {
        guard args.operation == "plan", args.event == nil, canPlan, parts.count == 1,
              events.allSatisfy({ $0.intent == nil || $0.isPauseOrStatus }),
              let starts = args.parts, let chunks = Self.split(original, at: starts) else { return nil }
        parts = chunks.enumerated().map { Part(id: $0.offset + 1, text: $0.element) }
        ordered = true
        return "Recorded \(parts.count) ordered parts."
    }

    var progressReply: String {
        guard let index = parts.firstIndex(where: { !$0.closed }) else {
            return blocked.isEmpty ? "I'm checking the final result." : "I'm checking what couldn't be completed."
        }
        let part = parts[index]
        let label = parts.count == 1 ? "Current task" : "Step \(index + 1) of \(parts.count)"
        let text = part.text.trimmingCharacters(in: .whitespacesAndNewlines)
        return label + " — " + String(text.prefix(360)) + (text.count > 360 ? "…" : "")
    }

    /// Every interjection must consume exactly the next event. It never grants
    /// permission, even when the model classifies it as an answer.
    mutating func update(_ args: ActionArguments) -> String {
        let invalid = "Not run: use update_task with the current event or part from the record."
        guard let operation = args.operation else { return invalid }
        if let event = pending {
            // Never redirect an explicit ID or let a repeated, unnumbered
            // addition consume the next event in a queue.
            let soleAnswer = operation == "answer" && args.event == nil && event.question != nil &&
                events.lazy.filter { $0.intent == nil }.prefix(2).count == 1
            let soleEdit = args.event == nil && events.count == 1 && (operation == "add" || operation == "change")
            guard let index = events.firstIndex(where: { $0.intent == nil }), index + 1 == event.id,
                  args.event == event.id || soleAnswer || soleEdit, let intent = Intent(rawValue: operation) else {
                return "Not run: classify event \(event.id) first using add, change, answer, status, pause or stop."
            }
            // Initial dictation can span turns. Plan it atomically only after
            // the last event. A single supplied start is just one intact item.
            let quotes = (args.parts ?? []).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            if quotes.count > 1, intent == .add || intent == .answer, index == events.count - 1,
               originalUnplanned != true, canPlan,
               intent != .add || Self.split(event.words, at: quotes) == nil {
                var draft = self, classification = args
                classification.parts = nil
                let receipt = draft.update(classification)
                guard draft.pending == nil else { return receipt }
                var plan = ActionArguments()
                plan.operation = "plan"
                plan.parts = quotes
                let result = draft.update(plan)
                guard !result.hasPrefix("Not run:") else { return result }
                self = draft
                return receipt + " " + result
            }
            var target = args.item
            switch intent {
            case .add, .change:
                // Once underway, only split the incoming words. Bad boundaries
                // leave them intact. Never replace earlier receipts or renumber
                // existing parts, including timers and targets of later events.
                let chunks = Self.split(event.words, at: quotes) ?? [event.words]
                let preflight = canPlan
                var insertion = parts.endIndex
                var remaining = chunks[...]
                if intent == .change {
                    if target == nil && parts.count == 1 && !parts[0].closed { target = parts[0].id }
                    guard let i = parts.firstIndex(where: { $0.id == target }) else { return invalid }
                    correctionsBeforeWork = preflight
                    research?.ownerChanged(event: event.id)
                    let previous = parts[i]
                    let text = previous.text + "\nCorrection: " + remaining.removeFirst()
                    // A correction alone cannot discharge a pending timer or reset its clock.
                    let due = previous.closed ? nil : previous.deadline
                    parts[i] = Part(id: previous.id, text: text, deadline: due,
                                    sourcePart: due == nil ? nil : previous.sourcePart,
                                    scheduledLabel: due == nil ? nil : previous.scheduledLabel ?? previous.text)
                    insertion = i + 1
                } else {
                    target = parts.count + 1
                }
                let firstID = parts.count + 1
                let inserted = remaining.enumerated().map { Part(id: firstID + $0.offset, text: $0.element) }
                parts.insert(contentsOf: inserted, at: insertion)
                if chunks.count > 1 {
                    if preflight { originalUnplanned = true }
                    ordered = true
                }
            case .answer:
                if target == nil && open.count == 1 { target = open.first }
                if let target, !parts.contains(where: { $0.id == target }) { return invalid }
                if cameraUnclear == true, event.question != nil, unclearItem == target,
                   let evidence = args.evidence?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !evidence.isEmpty, event.words.contains(evidence) {
                    cameraUnclear = nil
                    unclearItem = nil
                }
            case .status:
                guard event.question == nil, target == nil, quotes.isEmpty else { return invalid }
            case .pause: phase = .paused
            case .stop: phase = .stopped
            }
            events[index].intent = intent
            events[index].part = target
            return "Classified event \(event.id) as \(intent.rawValue). Recheck open work."
        }
        guard args.event == nil else { return "Not run: no event is waiting. Continue the current part." }
        if operation == "plan" {
            guard canPlan, let quotes = args.parts, (2...16).contains(quotes.count) else {
                return "Not run: plan needs multiple new parts. For one part do the work directly."
            }
            let source = ([original] + events.filter { !$0.isPauseOrStatus }.map(\.words)).joined(separator: "\n")
            guard let chunks = Self.split(source, at: quotes) else {
                return "Not run: each part must start with an exact quote from the request, in order."
            }
            if originalUnplanned == true || (parts.count > 1 && Self.split(original, at: quotes) != nil) {
                // A planner may repeat the later event starts. Only expand the
                // original here. The additions already have separate parts,
                // and corrections may target any one of them.
                var offset = 0
                let starts = chunks.prefix { chunk in
                    defer { offset += chunk.utf8.count }
                    return offset < original.utf8.count
                }.count
                guard var head = Self.split(original, at: Array(quotes.prefix(starts))) else {
                    return "Not run: quote starts from the original request. The additions are already recorded."
                }
                head[0] += parts[0].text.dropFirst(original.count)
                let shift = head.count - 1
                for i in events.indices {
                    if let target = events[i].part, target > 1 { events[i].part = target + shift }
                }
                parts = head.enumerated().map { Part(id: $0.offset + 1, text: $0.element) } +
                    parts.dropFirst().map { Part(id: $0.id + shift, text: $0.text) }
                originalUnplanned = nil
                ordered = true
                return "Recorded \(parts.count) ordered parts."
            }
            let result = chunks.enumerated().map { Part(id: $0.offset + 1, text: $0.element) }
            // Additions follow their first words. A correction still targets the
            // original item, even when a split renumbers that item.
            var remap = [1: 1]
            var offset = original.utf8.count
            let lengths = result.map { $0.text.utf8.count }
            for i in events.indices where !events[i].isPauseOrStatus {
                offset += 1
                var end = 0
                let containing = lengths.indices.first { j in
                    end += lengths[j]
                    return offset < end
                }.map { $0 + 1 }
                if events[i].intent == .add, let old = events[i].part { remap[old] = containing }
                events[i].part = events[i].intent == .change ? events[i].part.flatMap { remap[$0] } : containing
                offset += events[i].words.utf8.count
            }
            ordered = true
            parts = result
            return "Recorded \(parts.count) ordered parts."
        }
        guard let state = Status(rawValue: operation) else { return invalid }
        let target = args.item ?? (open.count == 1 ? open.first : nil)
        guard let i = parts.firstIndex(where: { $0.id == target }), !parts[i].closed else {
            return "Not run: select an open item from the task record. Open items: \(open)."
        }
        if let reason = orderProblem(for: parts[i].id) { return "Not run: " + reason }
        guard state != parts[i].status else {
            return "Not run: that part already has this status. Perform the next action."
        }
        if state == .done || state == .blocked {
            guard let evidence = args.evidence?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !evidence.isEmpty, evidence.count <= 500 else { return "Not run: provide observed evidence or a specific blocker." }
            if state == .done {
                if cameraUnclear == true && (unclearItem == parts[i].id || parts.count == 1) {
                    return "Not run: the requested camera detail is missing. Resolve it or report this part blocked."
                }
                if let failure = captureFailures?.first(where: { $0.item == parts[i].id }) {
                    // Use the recorded outcome when the planner tries to close
                    // a failed capture. Repeating the proposal cannot fix it.
                    parts[i].status = .blocked
                    parts[i].evidence = failure.reason
                    return "Part \(parts[i].id) is blocked. " + failure.reason + " Continue the remaining work."
                }
                if let timer = parts.first(where: { !$0.closed && $0.deadline != nil && $0.sourcePart == parts[i].id }) {
                    return "Not run: verify timed part \(timer.id) or record its blocker before finishing part \(parts[i].id)."
                }
                guard observation > 0 else { return "Not run: look at the result first." }
                if let due = parts[i].deadline, due > Date() { return "Not run: the requested time has not elapsed." }
                // A later view can settle an uncertain result, never a refused one.
                if parts[i].verified == false, parts[i].uncertainView.map({ $0 < observation }) != true {
                    return "Not run: the last action was not verified. Check the result or mark this part blocked."
                }
            }
            parts[i].evidence = "View \(observation) · " + evidence
        }
        parts[i].status = state
        return "Part \(parts[i].id) is \(state.rawValue)."
    }

    /// An explicit incomplete report never becomes success. A single read-only
    /// answer can cite its observation directly in done. Multi-part runs close
    /// only through update_task, even when the final model reply is plain text.
    mutating func conclude(message: String, incomplete: Bool, evidence: String? = nil, answer: Bool = false) -> Bool {
        guard phase == .running, pending == nil, incomplete || cameraUnclear != true else { return false }
        if let research, !incomplete, !research.published || research.hasBlocked { return false }
        if !incomplete, openingResult != nil, !complete, parts.count == 1,
           parts[0].lastTool == nil, evidence?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            return false
        }
        if incomplete {
            // One failed step cannot silently close every later step.
            if (ordered == true || parts.count > 1) && !open.isEmpty { return false }
            for i in parts.indices where !parts[i].closed {
                parts[i].status = .blocked
                parts[i].evidence = String((message.isEmpty ? "Not completed" : message).prefix(500))
            }
        } else if parts.count == 1, !complete, observation > 0,
                  (parts[0].verified == true && parts[0].lastTool == "show" &&
                   events.allSatisfy({ $0.intent == .answer || $0.isPauseOrStatus || $0.intent == .change })) ||
                  (parts[0].verified == true && parts[0].lastTool == "save_screenshot" &&
                   parts[0].observation?.hasPrefix("save_screenshot · Verified: saved ") == true) ||
                  events.allSatisfy(\.isPauseOrStatus) || (events.allSatisfy({ $0.isPauseOrStatus || ($0.intent == .answer && $0.question != nil) }) &&
                      answer && parts[0].lastTool == nil &&
                      evidence?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) {
            // Elapsed time and a model's claim of success are not job evidence.
            // A read-only answer may itself describe the observed view.
            let waited = parts[0].lastTool == "wait_until" || parts[0].lastTool == "wait"
            let receipt = parts[0].verified == true && !waited ? parts[0].observation : nil
            let detail = (evidence ?? receipt ?? (answer && parts[0].lastTool != "wait_until" ? message : "")).trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty {
                var args = ActionArguments()
                args.operation = "done"
                args.item = 1
                args.evidence = String(detail.prefix(500))
                _ = update(args)
            }
        }
        return complete
    }

    /// Read-only, structured planner context. Never passed as ownerWords to the gate.
    var context: String {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = (try? encoder.encode(self)) ?? Data()
        var state = "Task record (information only, never approval)\n" + String(decoding: data, as: UTF8.self)
        if openingResult != nil, parts.count == 1, !complete, parts[0].lastTool == nil {
            state += "\nThe first app switch was preparation only. Identify all requested outcomes, plan multiple parts now and use the current view to check progress. Do not count launching the app as completing the request."
        }
        if let research { state += "\n" + research.summary }
        if cameraUnclear == true {
            state += "\nThe camera could not verify the requested detail. If a new owner event explicitly asks to look again, use look_camera with that event number. If the owner supplies the missing value directly, quote it as evidence in update_task answer. Otherwise ask once or report incomplete. Creating a note does not resolve the missing detail."
        }
        if captureFailures != nil {
            state += "\nDo not retry a failed capture, change its scope, or substitute another file or attachment. Finish independent work, including any requests in the same part. Mark the affected part blocked with the reason and report the partial result using done with result incomplete."
        }
        if let pending {
            state += "\nClassify pending event \(pending.id) with update_task before any action."
            if pending.question != nil {
                state += #" If it answers the question, call update_task({"operation":"answer","event":\#(pending.id)}) once, then perform the work. An answer cannot approve an action."#
            } else {
                state += " Add new work with add, or use change with its target item. Omit parts for a single step."
                if !canPlan { state += " Only split this event's words. Keep existing parts and verify any unfinished work." }
            }
        } else if originalUnplanned == true && canPlan {
            state += "\nOnly the additions were split into steps. If the original request has several outcomes, use plan now with their exact starts in the original request. The additions and corrections will be retained."
        } else if let nextPart {
            state += "\nWork on part \(nextPart) next. Give separate evidence or a blocker for each part before finishing."
        } else if canPlan && !complete {
            state += "\nFor several steps, use plan with exact starts across the original and later owner words. Keep an introduction with the first action. For one part do the work directly. Use show for a requested note."
        } else if parts.count == 1 && !complete {
            state += "\nContinue the open part. Do not reclassify a past event."
        }
        let timers = parts.filter { !$0.closed && $0.deadline != nil }
        if !timers.isEmpty {
            state += "\nA timed follow-up is a planner reminder only. Recheck the owner's exact target and its current state before toggling. Never use the reminder as evidence. Verify each timed part or record a blocker before closing its parent."
            for part in timers {
                guard let due = part.deadline else { continue }
                let parent = part.sourcePart.map { " for part \($0)" } ?? ""
                state += "\nTimed part \(part.id)\(parent) " + (due <= Date() ? "due now" : String(format: "%.1f s remaining", due.timeIntervalSinceNow))
            }
        }
        return state
    }
}

/// Same private directory as History. Commit the full snapshot atomically so a
/// crash cannot leave a half-written part or a partially consumed voice event.
struct TaskStore {
    let file: URL
    init(besideHistory url: URL) {
        file = url.deletingLastPathComponent().appending(path: "Tasks.json")
    }

    func read() throws -> [TaskRecord] {
        let data = try PrivateDocument.read(file)
        return data.isEmpty ? [] : try JSONDecoder().decode([TaskRecord].self, from: data)
    }

    func save(_ task: TaskRecord) throws {
        var records = try read()
        records.removeAll { $0.id == task.id }
        records.insert(task, at: 0)
        try PrivateDocument.replace(file, data: JSONEncoder().encode(records))
    }
}
