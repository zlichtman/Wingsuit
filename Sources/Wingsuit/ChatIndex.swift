import Foundation

/// Filters and presentation never change the IDs used for opening or renaming a saved chat.
struct ChatIndex {
    enum Order: String, CaseIterable {
        case recent = "Newest first"
        case oldest = "Oldest first"
        case model = "Model"
        case title = "Conversation title"
    }

    struct Row: Identifiable {
        let chat: History.Section
        let title: String
        let model: String
        let recorded: [String]
        let date: Date?
        let tasks: [TaskRecord]
        var id: Int { chat.id }

        var preview: String? {
            // A paused second request must not show the first one's success.
            let entries = chat.entries
            let last = entries.lastIndex { $0.kind == "run" } ?? entries.startIndex
            var fallback: String?
            for entry in entries[last...].reversed() {
                let text = entry.text.prefix(106).split(whereSeparator: \.isWhitespace).joined(separator: " ")
                guard !text.isEmpty else { continue }
                if entry.kind == "run" { break }
                if entry.kind == "problem" || entry.kind == "outcome" {
                    if ["Task completed", "Task paused", "Stopped."].contains(text) { continue }
                    return ChatTranscript.safeProblem(text)
                }
                if entry.kind == "question" { return text }
                if let question = entry.legacyQuestion { return String(question.question.prefix(106)) }
                if entry.kind == "reply", text != title { return text }
                if entry.kind == "answer", fallback == nil { fallback = "You · " + text }
                if entry.kind == "request", fallback == nil,
                   entries.first(where: { $0.kind == "request" })?.id != entry.id { fallback = text }
                if let step = entry.modelStep, fallback == nil,
                   step.detail.hasPrefix("Couldn’t") || step.detail.hasSuffix("failed") { fallback = step.detail }
            }
            return fallback
        }
    }

    struct Group: Identifiable {
        let id: String
        var rows: [Row]
    }

    let groups: [Group]
    let unlinked: [TaskRecord]
    var first: Int? { groups.first?.rows.first?.id }

    init(_ sections: [History.Section], query: String, order: Order, tasks: [TaskRecord] = [],
         calendar: Calendar = .current, now: Date = .now) {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Assign by saved run ID before filtering. A resumed task may have
        // older sections, but offers one control on its most recent chat.
        var owner = [UUID: Int]()
        if !tasks.isEmpty {
            for chat in sections {
                for id in chat.runIDs { owner[id] = max(owner[id] ?? chat.id, chat.id) }
            }
        }
        func matches(_ task: TaskRecord) -> Bool {
            term.isEmpty || task.original.localizedStandardContains(term) ||
                task.model.localizedStandardContains(term) ||
                (task.phase == .running ? "In progress" : "Paused").localizedStandardContains(term)
        }
        let saved = tasks.filter(\.resumable)
        unlinked = saved.filter { owner[$0.id] == nil && matches($0) }
        var rows = [Row]()
        for chat in sections {
            let raw = chat.modelName.trimmingCharacters(in: .whitespaces)
            let recorded = chat.recordedModels
            let name = raw.isEmpty ? (recorded.first ?? "Unknown model") : raw
            let linked = saved.filter { owner[$0.id] == chat.id }
            guard chat.matches(term) || linked.contains(where: matches) else { continue }
            rows.append(Row(chat: chat, title: chat.chatTitle, model: name,
                            recorded: recorded, date: chat.date, tasks: linked))
        }
        rows.sort { a, b in
            if order == .model, a.model != b.model {
                let compare = a.model.localizedStandardCompare(b.model)
                return compare == .orderedSame ? a.model < b.model : compare == .orderedAscending
            }
            if order == .title {
                let compare = a.title.localizedStandardCompare(b.title)
                if compare != .orderedSame { return compare == .orderedAscending }
            }
            if let left = a.date, let right = b.date {
                if left != right { return order == .oldest ? left < right : left > right }
            } else if a.date != b.date { return a.date != nil }
            return order == .oldest ? a.id < b.id : a.id > b.id
        }

        var result = [Group]()
        var day: Date?
        var dayTitle = "Undated"
        for row in rows {
            let title: String
            switch order {
            case .model: title = row.model
            case .title: title = ""
            case .recent, .oldest:
                let current = row.date.map { calendar.startOfDay(for: $0) }
                if current != day {
                    day = current
                    if let current {
                        let offset = calendar.dateComponents([.day], from: current, to: calendar.startOfDay(for: now)).day
                        switch offset {
                        case 0: dayTitle = "Today"
                        case 1: dayTitle = "Yesterday"
                        default: dayTitle = current.formatted(date: .abbreviated, time: .omitted)
                        }
                    } else { dayTitle = "Undated" }
                }
                title = dayTitle
            }
            if result.last?.id != title { result.append(Group(id: title, rows: [])) }
            result[result.count - 1].rows.append(row)
        }
        groups = result
    }
}

/// Present each event once. Structured steps carry the role and time of the model
/// that actually ran. Legacy actions never inherit the selected model by guesswork.
struct ChatTranscript {
    static func safeProblem(_ text: String) -> String {
        text.contains("{") || text.contains("arguments:") ? "Check the last step before continuing." : text
    }
    struct Item: Identifiable {
        enum Kind { case owner, input, reply, question, turn, action, approval, declined, skipped, stopped, issue, outcome, status, mic }
        let id: Int
        let kind: Kind
        let title: String
        let text: String
        let clock: String
        let day: Int
        let step: History.ModelStep?
        var parts: [String] = []
        var taskContext: String? = nil
        var observation: String? = nil

        var icon: String {
            if let step {
                switch step.tool {
                case nil: return "brain"
                case "click": return "cursorarrow.click"
                case "use_app": return "hand.tap"
                case "drag": return "hand.draw"
                case "scroll": return "arrow.up.and.down"
                case "press_keys": return "keyboard"
                case "type_text": return "text.cursor"
                case "open_app": return "macwindow"
                case "look_closer": return "magnifyingglass"
                case "look_camera": return "camera"
                case "save_screenshot": return "camera.viewfinder"
                case "record_clip": return "video"
                case "ask_owner": return "questionmark.bubble"
                case "show": return "note.text"
                case "wait", "wait_until": return "hourglass"
                case "done": return "flag"
                case "research": return "book"
                case "update_task": return "checklist"
                default: return "wrench.and.screwdriver"
                }
            }
            switch kind {
            case .owner: return "person"
            case .input: return "cursorarrow.click"
            case .reply: return "sparkles"
            case .question: return "questionmark.bubble"
            case .turn: return "brain"
            case .action: return "cursorarrow"
            case .approval: return "checkmark.shield"
            case .outcome: return "checkmark.circle"
            case .declined: return "hand.raised"
            case .skipped: return "forward.end"
            case .stopped: return "stop.circle"
            case .issue: return "exclamationmark.triangle"
            case .mic: return "mic"
            case .status: return "info.circle"
            }
        }

        var key: String {
            switch step?.tool {
            case "press_keys": "Keys"
            case "type_text": "Type"
            case "update_task": "Task"
            case "ask_owner": "Ask"
            case "save_screenshot": "Screenshot"
            case "record_clip": "Clip"
            case "look_closer": "Look closer"
            case "look_camera": "Camera"
            case "done": "Finish"
            default: title
            }
        }

        var summary: String {
            guard step != nil else { return text }
            switch text {
            case "Screen location":
                return step?.purpose == nil ? "Purpose wasn’t recorded" : ""
            case "Returned a reply": return "Replied"
            case "Chose the next step": return "Chose next step"
            case "Resumed after driver · Chose the next step": return "Resumed planning"
            case "Proposed a final answer": return "Proposed result"
            case "Keyboard input", "Asked for information", "Result returned": return ""
            default: return text
            }
        }

        func matches(_ term: String) -> Bool {
            !term.isEmpty && (step?.matches(term) == true ||
                taskContext?.localizedStandardContains(term) == true ||
                parts.contains { $0.localizedStandardContains(term) } ||
                [title, text, clock, key, summary].contains { $0.localizedStandardContains(term) })
        }
    }

    private(set) var items = [Item]()
    private(set) var requests = 0
    private(set) var tools = 0

    /// A part is context, never a guess about the purpose of a particular click.
    /// Discard uncertain links at run changes, corrections and conflicting states.
    private struct PlanContext {
        var run: UUID?
        var parts: [String] = []
        var doing = Set<Int>()

        mutating func observe(_ entry: History.Entry, plan: [String]) -> String? {
            if entry.kind == "run" { self = Self(run: UUID(uuidString: entry.text)) }
            if entry.kind == "request" || entry.kind == "answer" || entry.kind == "outcome" {
                doing.removeAll()
            }
            guard run != nil, let step = entry.modelStep else { return nil }
            if step.tool == "update_task" {
                if step.planCount != nil {
                    parts = plan
                    doing.removeAll()
                } else if step.detail.hasPrefix("Classified ") {
                    parts = []
                    doing.removeAll()
                } else if step.detail.hasPrefix("Part ") {
                    let fields = step.detail.split(separator: " ")
                    guard fields.count == 4, fields[2] == "is", let part = Int(fields[1]) else {
                        doing.removeAll()
                        return nil
                    }
                    if fields[3] == "doing." { doing.insert(part) } else { doing.remove(part) }
                }
            }
            guard step.purpose == nil, step.detail == "Screen location",
                  step.tool == "click" || step.tool == "drag", doing.count == 1,
                  let number = doing.first, number > 0, number <= parts.count else { return nil }
            return "For part \(number) · " + parts[number - 1]
        }
    }

    init(_ chat: History.Section) {
        let entries = chat.entries
        let structured = entries.contains { $0.modelStep != nil }
        var receipts = [String: Int]()
        var duplicates = Set<Int>()
        var selected = chat.modelName
        var context = PlanContext()
        for (entry, day) in Self.ordered(entries) {
            if entry.kind == "observation" {
                if ["Screen changed", "No visible change"].contains(entry.text),
                   let last = items.indices.last, let tool = items[last].step?.tool,
                   ["click", "press_keys", "drag"].contains(tool) {
                    items[last].observation = entry.text
                }
                continue
            }
            let parts = entry.modelStep?.parts ?? chat.legacyParts[entry.id] ?? []
            let linked = context.observe(entry, plan: parts)
            if entry.kind == "selected" {
                if !entry.text.isEmpty, selected != entry.text {
                    selected = entry.text
                    items.append(Item(id: entry.id, kind: .status, title: "Model switch", text: selected,
                                      clock: entry.time, day: day, step: nil))
                }
                continue
            }
            if let ask = entry.legacyQuestion {
                items.append(Item(id: entry.id, kind: .question, title: "Question", text: ask.question,
                                  clock: entry.time, day: day, step: nil))
                let words = chat.legacyAnswers[entry.id]
                let placeholder = ask.characters.map { "Only the length was saved (\($0) characters)." }
                items.append(Item(id: -entry.id - 1, kind: ask.characters == nil ? .skipped : .owner,
                                  title: ask.characters == nil ? "Question skipped" : words == nil ? "Your reply unavailable" : "You",
                                  text: words ?? placeholder ?? "", clock: entry.time, day: day, step: nil))
                continue
            }
            if let step = entry.modelStep {
                if let tool = step.tool {
                    tools += 1
                    if let id = receipts.removeValue(forKey: tool) { duplicates.insert(id) }
                    // Older capture receipts began with an outcome or path, not a tool ID.
                    if ["save_screenshot", "record_clip"].contains(tool), let last = items.last,
                       last.kind == .action, last.step == nil, last.id + 1 == entry.id {
                        duplicates.insert(last.id)
                    }
                } else {
                    requests += 1
                    receipts.removeAll()
                }
            } else if entry.isMessage {
                receipts.removeAll()
            } else if entry.kind == "action" {
                receipts[Self.operation(entry)] = entry.id
            }
            guard let row = Self.display(entry, structured: structured) else { continue }
            if entry.kind == "problem", items.last?.kind == .issue, items.last?.text == row.2 { continue }
            if entry.kind == "problem", entry.text == "Stopped.", items.last?.kind == .stopped { continue }
            items.append(Item(id: entry.id, kind: row.0, title: row.1, text: row.2,
                              clock: entry.time, day: day, step: entry.modelStep,
                              parts: parts, taskContext: linked))
        }
        items.removeAll { duplicates.contains($0.id) }
    }

    /// Older logs append the queued microphone setup immediately after the request.
    /// Move just that prefix, then retain append order for equal seconds and unwrap midnight.
    private static func ordered(_ entries: [History.Entry]) -> [(History.Entry, Int)] {
        var values = entries
        if let first = entries.first, first.kind == "request", let start = first.secondOfDay {
            let setup = entries.dropFirst().prefix {
                guard $0.isMicSetup, let time = $0.secondOfDay else { return false }
                return time == start || (time < start && start - time < 43_200) || time - start > 43_200
            }
            if !setup.isEmpty {
                values.removeFirst()
                values.insert(first, at: setup.count)
            }
        }
        var day = 0, requestDay = 0
        var previous: Int?
        var foundRequest = false
        let result = values.map { entry -> (History.Entry, Int) in
            if let seconds = entry.secondOfDay {
                if let previous, previous - seconds > 43_200 { day += 1 }
                previous = seconds
            }
            if entry.kind == "request", !foundRequest { requestDay = day; foundRequest = true }
            return (entry, day)
        }
        return result.map { ($0.0, $0.1 - requestDay) }
    }

    private static func operation(_ entry: History.Entry) -> String {
        String(entry.text.prefix { $0.isLetter || $0 == "_" })
    }

    private typealias Row = (Item.Kind, String, String)

    private static func display(_ entry: History.Entry, structured: Bool) -> Row? {
        let text = entry.text
        if let step = entry.modelStep {
            let title = step.tool == nil ? step.roleTitle : step.operation
            let detail = step.detail
            if detail.hasPrefix("Skipped") || detail.hasPrefix("Not run") { return (.skipped, title, detail) }
            if detail == "Stopped" || detail.hasPrefix("Interrupted") { return (.stopped, title, detail) }
            if detail == "Declined" { return (.declined, title, detail) }
            if detail.hasPrefix("Couldn’t") || detail.hasSuffix("failed") { return (.issue, title, detail) }
            return (step.tool == nil ? .turn : .action, title, detail)
        }
        switch entry.kind {
        case "request", "answer": return (.owner, "You", text)
        case "question": return (.question, "Question", text)
        case "skipped": return (.skipped, "Skipped", text)
        case "routing": return (.status, "Routing", text)
        case "review": return (.status, "Why review", text)
        case "outcome":
            if text == "Task completed" { return (.outcome, text, "") }
            if text == "Task paused" { return (.stopped, text, "") }
            return (.issue, "Outcome", safeProblem(text))
        case "reply": return (.reply, "Wingsuit", text)
        case "problem":
            return (.issue, "Problem", safeProblem(text))
        case "model": return (.status, "Model details unavailable", "")
        case "approval":
            // Whitelist the original approval metadata. Old files could also
            // contain the proposed command, a screen label or the owner's words.
            let categories = ["sending": "Send", "deleting": "Delete", "terminal": "Terminal", "other": "Action"]
            let category = categories[String(text.prefix { $0.isLetter })] ?? "Action"
            let decision = text.components(separatedBy: " · ").last ?? ""
            let method = ["voice", "typing", "click"].first { decision.hasSuffix(" by " + $0) }
            let detail = category + (method.map { " · " + $0.capitalized } ?? "")
            if decision == "withdrawn" { return (.status, "Approval withdrawn", detail) }
            if decision.hasPrefix("declined by ") { return (.declined, "Declined", detail) }
            if decision.hasPrefix("approved by ") { return (.approval, "Approved", detail) }
            return (.status, "Approval", detail)
        case "action":
            // The original executor receipts contain key chords, app names, positions
            // and file paths. Show only a recognized operation and a safe result.
            if TaskWorkspace.Receipt(rawValue: text) != nil {
                return (.status, "Task windows", text)
            }
            let name = operation(entry)
            if name == "workspace", structured { return nil }
            let names = ["click", "drag", "scroll", "wait", "wait_until", "type_text", "press_keys", "open_app", "use_app",
                         "look_camera", "show", "clear", "save_screenshot", "record_clip", "workspace"]
            let title = names.contains(name) ? name.replacingOccurrences(of: "_", with: " ").capitalized : "Action"
            let status = text.components(separatedBy: " · ").last ?? ""
            if ["attempted", "verified", "preview", "incomplete", "unconfirmed", "declined", "withdrawn", "skipped"].contains(status) {
                return (.action, title, status.capitalized)
            }
            return (.action, title, "")
        case "note":
            if text.hasPrefix("told the model: ") {
                var actions = [String]()
                if let start = text.range(of: "Since your last picture the owner ") {
                    let details = text[start.upperBound...]
                    if details.contains("clicked") { actions.append("Clicked") }
                    if details.contains("scrolled") { actions.append("Scrolled") }
                    if details.contains("pressed keys") { actions.append("Pressed keys") }
                }
                if text.contains("The owner moved the pointer") { actions.append("Moved the pointer") }
                return actions.isEmpty ? nil : (.input, "You", actions.joined(separator: " · "))
            }
            if entry.isMicSetup {
                if text.hasPrefix("Microphone input interrupted") { return (.mic, "Reconnecting microphone", "") }
                return (.mic, "Microphone ready", text.contains("echo cancellation on") ? "Echo cancellation on" : "")
            }
            if text.hasPrefix("Stopped.") { return (.stopped, "Task stopped", "") }
            if text == "Task paused." { return (.stopped, "Task paused", "") }
            if text.hasPrefix("Resumed from saved") { return (.status, "Task resumed", "") }
            if text.hasPrefix("practice:") { return (.status, "Practice mode", "No actions on your Mac") }
            if text.hasPrefix("Chat only.") { return (.status, "Chat only", "") }
            guard !structured else { return nil }
            if text.hasPrefix("the model asked:") { return (.status, "Asked for information", "") }
            if text.hasPrefix("showed ") { return (.status, "Displayed on screen", "") }
            if text.hasPrefix("model answered in "), let seconds = Double(text.split(separator: " ").dropFirst(3).first ?? ""),
               seconds.isFinite, seconds >= 0 { return (.status, "Model answered", String(format: "%.1f s", seconds)) }
            return nil
        default: return nil
        }
    }
}
