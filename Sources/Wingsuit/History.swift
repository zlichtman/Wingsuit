import AppKit
import WingsuitKernel

/// Everything Wingsuit is asked and does, written down as it happens, on this Mac only: each
/// request, the model, every action with its result, and every reply. The owner can read it in
/// any text editor and clear it. Kept in Application Support/Wingsuit/History.md.
@MainActor
final class History {
    enum Kind: String {
        case request, reply, action, note, problem, approval
        case run, question, answer, skipped, outcome, routing, review, observation
    }

    let file: URL

    // A chat is a conversation, and may contain many task runs. Only the
    // foreground app joins them. Replays, imports and fixtures stay isolated.
    private let continuous: Bool
    private var currentSession: UUID?
    func endSession() {
        currentSession = nil
        forNextRequest = []
    }

    init(file: URL? = nil, continuous: Bool = false) {
        self.continuous = continuous
        if let file {
            self.file = file
        } else {
            let folder = URL.applicationSupportDirectory.appending(path: "Wingsuit", directoryHint: .isDirectory)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            let descriptor = open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if descriptor >= 0 {
                _ = fchmod(descriptor, 0o700)
                close(descriptor)
            }
            self.file = folder.appending(path: "History.md")
        }
    }

    private let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private let day: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    /// Lines noted while nothing was being asked, kept for the next request's section with the time
    /// they happened, so they never land at the end of an earlier, unrelated chat.
    private var forNextRequest: [String] = []

    /// Keep the same section through mic reconnections, model switches,
    /// cancellations and pauses. Never append to a different or replaced log.
    func begin(_ request: String, model: String) {
        let now = Date()
        let stamp = time.string(from: now)
        let heading: String
        if continuous, let currentSession,
           let last = sections(limit: 1).first,
           last.lines.first == "Session: " + currentSession.uuidString {
            heading = "- \(stamp) selected: \(oneLine(model))\n"
        } else {
            let token = continuous ? UUID() : nil
            currentSession = token
            let metadata = token.map { "Session: " + $0.uuidString + "\n" } ?? ""
            heading = "\n## \(day.string(from: now)) \u{00B7} \(oneLine(model))\n\n" + metadata
        }
        append(heading + forNextRequest.joined() + "- \(stamp) request: \(oneLine(request))\n")
        forNextRequest = []
    }

    func record(_ kind: Kind, _ text: String) {
        append("- \(time.string(from: Date())) \(kind.rawValue): \(oneLine(text))\n")
    }

    /// Keep provenance beside the request it belongs to, in the existing local log.
    /// A structured line preserves punctuation in model IDs and separates operation
    /// time from inference time. No tool arguments or images are needed.
    struct ModelStep: Codable, Equatable, Sendable {
        enum Role: String, Codable, Sendable { case planner = "Planner", driver = "Driver" }
        let role: Role
        let model: String
        let source: String
        let detail: String
        let seconds: Double?
        let tool: String?
        /// Owner wording at the time of the split. Never save tool arguments or receipts.
        var parts: [String]? = nil
        var purpose: String? = nil

        var planCount: Int? {
            guard tool == "update_task", role == .planner else { return nil }
            return (2...16).first { detail.hasSuffix("Recorded \($0) ordered parts.") }
        }

        var roleTitle: String { role == .driver ? "Fast" : "Planner" }

        var operation: String {
            guard let tool else { return "Model request" }
            let words = tool.replacingOccurrences(of: "_", with: " ")
            return words.prefix(1).uppercased() + words.dropFirst()
        }

        var duration: String? {
            guard let seconds, seconds.isFinite, seconds >= 0 else { return nil }
            if seconds > 0 && seconds < 0.001 { return "<1 ms" }
            if seconds < 1 { return String(format: "%.0f ms", seconds * 1000) }
            return String(format: "%.2f s", seconds)
        }

        func matches(_ term: String) -> Bool {
            ([role.rawValue, roleTitle, model, source, detail, tool ?? "", operation, duration ?? "", purpose ?? ""] + (parts ?? []))
                .contains { $0.localizedStandardContains(term) }
        }
    }

    func modelStep(driver: Bool, model: String, source: String, detail: String, seconds: Double?, tool: String? = nil,
                   parts: [String]? = nil, purpose: String? = nil) {
        func clean(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        let id = clean(model)
        guard !id.isEmpty else { return }
        let name = clean(tool ?? "")
        var step = ModelStep(role: driver ? .driver : .planner, model: id, source: clean(source),
                             detail: String(clean(detail).prefix(500)),
                             seconds: seconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
                             tool: name.isEmpty ? nil : name)
        if let parts, step.planCount == parts.count {
            step.parts = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        if !name.isEmpty, let purpose = purpose.map(clean), !purpose.isEmpty, purpose != step.detail {
            step.purpose = String(purpose.prefix(180))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(step) else { return }
        append("- \(time.string(from: Date())) model: \(String(decoding: data, as: UTF8.self))\n")
    }

    /// Records a line in the next request's section rather than the last one (the microphone's
    /// set-up, noted when it opens before anything is asked).
    func recordWithNextRequest(_ kind: Kind, _ text: String) {
        forNextRequest.append("- \(time.string(from: Date())) \(kind.rawValue): \(oneLine(text))\n")
    }

    struct Entry: Identifiable {
        let id: Int
        let time: String
        let kind: String
        let text: String
        let modelStep: ModelStep?

        init(id: Int, line: String) {
            self.id = id
            let parts = line.split(separator: " ", maxSplits: 2)
            guard parts.count == 3, parts[0].count == 8, parts[1].hasSuffix(":") else {
                time = ""
                kind = "note"
                text = line
                modelStep = nil
                return
            }
            time = String(parts[0])
            kind = String(parts[1].dropLast())
            modelStep = kind == "model" ? try? JSONDecoder().decode(ModelStep.self, from: Data(parts[2].utf8)) : nil
            let body = String(parts[2]).replacingOccurrences(of: " ↵ ", with: "\n")
            let prefixes = ["added while working: ", "added during startup: ", "queued while confirming: "]
            if kind == "request", let prefix = prefixes.first(where: { body.hasPrefix($0) }) {
                text = String(body.dropFirst(prefix.count))
            } else { text = body }
        }

        var isMessage: Bool { ["request", "reply", "question", "answer"].contains(kind) }
        var isMicSetup: Bool {
            kind == "note" && (text.hasPrefix("microphone:") || text.hasPrefix("Microphone input interrupted"))
        }
        var legacyQuestion: (question: String, characters: Int?)? {
            let prefix = "the model asked: "
            guard kind == "note", text.hasPrefix(prefix), let boundary = text.range(of: " -> ", options: .backwards),
                  text.distance(from: text.startIndex, to: boundary.lowerBound) >= prefix.count else { return nil }
            let question = String(text[..<boundary.lowerBound].dropFirst(prefix.count))
            let answer = text[boundary.upperBound...]
            if answer == "no answer" { return (question, nil) }
            guard answer.hasPrefix("answered ("), answer.hasSuffix(" characters)"),
                  let count = Int(answer.dropFirst(10).dropLast(12)), count > 0 else { return nil }
            return (question, count)
        }
        var secondOfDay: Int? {
            let fields = time.split(separator: ":").compactMap { Int($0) }
            guard fields.count == 3, (0..<24).contains(fields[0]),
                  (0..<60).contains(fields[1]), (0..<60).contains(fields[2]) else { return nil }
            return fields[0] * 3600 + fields[1] * 60 + fields[2]
        }
    }

    /// The index starts at the oldest request, so appending new chats doesn't move an open one.
    struct Section: Identifiable, Hashable {
        let id: Int
        let title: String
        let lines: [String]
        var customTitle: String? = nil
        /// Display-only recovery. Never rewrite old files as part of browsing history.
        var legacyAnswers: [Int: String] = [:]
        var legacyParts: [Int: [String]] = [:]
        var runIDs: Set<UUID> { Set(entries.filter { $0.kind == "run" }.compactMap { UUID(uuidString: $0.text) }) }
        var runID: UUID? { entries.first { $0.kind == "run" }.flatMap { UUID(uuidString: $0.text) } }

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.id == rhs.id && lhs.title == rhs.title && lhs.lines == rhs.lines && lhs.customTitle == rhs.customTitle
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(id)
            hasher.combine(title)
            hasher.combine(lines)
            hasher.combine(customTitle)
        }

        private static let storedDate: DateFormatter = {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyy-MM-dd HH:mm"
            return formatter
        }()

        var date: Date? { Self.storedDate.date(from: String(title.prefix(16))) }
        var modelName: String { title.components(separatedBy: " · ").dropFirst().joined(separator: " · ") }
        var entries: [Entry] {
            lines.enumerated().compactMap { index, line in
                guard index != 0 || !line.hasPrefix("Session: ") else { return nil }
                return Entry(id: index, line: line)
            }
        }
        /// Retain the selected model in the index, but never infer an actual
        /// model call or a role for an older section from its title.
        var recordedModels: [String] {
            var names: [String] = []
            for line in lines where line.contains(" model: ") {
                guard let step = Entry(id: 0, line: line).modelStep, !step.model.isEmpty,
                      !names.contains(step.model) else { continue }
                names.append(step.model)
            }
            return names
        }

        /// Name older chats locally too. Only the first request contributes to the default title.
        var chatTitle: String {
            if let customTitle { return customTitle }
            let request = lines.lazy.map { Entry(id: 0, line: $0) }.first { $0.kind == "request" }
            guard let first = request?.text.split(whereSeparator: \.isNewline).first else { return "Untitled chat" }
            var text = first.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let original = text
            text = text.replacingOccurrences(of: #"(?i)^(?:(?:hey wingsuit|wingsuit|please|could you|can you|would you|i'd like you to|i want you to|go ahead and)[, ]+)+"#, with: "", options: .regularExpression)
            if text.isEmpty { text = original }
            if text.hasSuffix("."), text.count > 1 { text.removeLast() }
            if text.isEmpty { return "Untitled chat" }
            text = text.prefix(1).uppercased() + text.dropFirst()
            guard text.count > 64 else { return text }
            let head = text.prefix(63)
            let cut = head.lastIndex(of: " ").map { head[..<$0] } ?? head
            return String(cut.count < 32 ? head : cut)
        }

        func matches(_ term: String) -> Bool {
            term.isEmpty || chatTitle.localizedStandardContains(term) || title.localizedStandardContains(term) ||
                legacyAnswers.values.contains { $0.localizedStandardContains(term) } ||
                legacyParts.values.contains { $0.contains { $0.localizedStandardContains(term) } } ||
                lines.contains { line in
                    if line.contains(" model: "), let step = Entry(id: 0, line: line).modelStep {
                        return step.matches(term)
                    }
                    return line.localizedStandardContains(term)
                }
        }
    }

    private static let namePrefix = "Chat title: "

    private func section(_ index: Int, _ chunk: String) -> Section {
        let lines = chunk.split(separator: "\n").map(String.init)
        var body = lines.dropFirst()
        var label: String?
        if let metadata = body.first, metadata.hasPrefix(Self.namePrefix) {
            label = String(metadata.dropFirst(Self.namePrefix.count))
            body = body.dropFirst()
        }
        return Section(id: index, title: lines.first ?? "",
                       lines: body.map { $0.hasPrefix("- ") ? String($0.dropFirst(2)) : $0 },
                       customTitle: label)
    }

    func sections(limit: Int = 60) -> [Section] {
        (try? readSections(limit: limit)) ?? []
    }

    /// Missing history is normal on first use. A failed read must never make
    /// the Chats window replace a previously loaded conversation with nothing.
    func readSections(limit: Int = .max) throws -> [Section] {
        let bytes = try PrivateDocument.read(file)
        guard !bytes.isEmpty else { return [] }
        guard let text = String(data: bytes, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        let chunks = text.components(separatedBy: "\n## ").dropFirst()
        guard !chunks.isEmpty || text.trimmingCharacters(in: .whitespacesAndNewlines) == "# Wingsuit history" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var chats = chunks.enumerated().reversed().prefix(limit).map { section($0, $1) }
        let legacy = chats.indices.filter { i in chats[i].lines.contains { $0.contains(" note: the model asked: ") } }
        let plans = chats.indices.filter { i in
            chats[i].lines.contains { $0.contains(" ordered parts.") && !$0.contains("\"parts\":[") }
        }
        if !legacy.isEmpty || !plans.isEmpty,
           let records = try? TaskStore(besideHistory: file).read(), !records.isEmpty {
            let steps = legacy.isEmpty ? [] : StepLog(besideHistory: file).read()
            for i in legacy {
                chats[i].legacyAnswers = Self.recover(chats[i], records: records, steps: steps)
            }
            let runs = Dictionary(grouping: records, by: \.id)
            for i in plans {
                var run: UUID?
                for entry in chats[i].entries {
                    if entry.kind == "run" { run = UUID(uuidString: entry.text) }
                    guard let step = entry.modelStep, step.parts == nil, let count = step.planCount,
                          let run, let matches = runs[run], matches.count == 1, let task = matches.first,
                          task.ordered == true, task.parts.count >= count else { continue }
                    // A later correction, timer or observation must never be
                    // presented as part of the original owner request.
                    let parts = task.parts.prefix(count).map(\.text)
                    let source = ([task.original] + task.events.map(\.words)).joined(separator: "\n")
                    let plan = parts.joined()
                    guard plan == source || source.hasPrefix(plan + "\n") else { continue }
                    chats[i].legacyParts[entry.id] = parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                }
            }
        }
        return chats
    }

    /// Old history retained only the answer length. Join it to exactly one task
    /// by UUID, never by nearby dates or similar requests. For pre-UUID history
    /// require the same step timing fingerprint inside this run's clock window.
    static func recover(_ chat: Section, records: [TaskRecord], steps: [StepRecord]) -> [Int: String] {
        let entries = chat.entries
        guard entries.contains(where: { $0.legacyQuestion?.characters != nil }),
              let request = entries.first(where: { $0.kind == "request" }) else { return [:] }
        let id: UUID
        if let explicit = chat.runID {
            id = explicit
        } else {
            guard let minute = chat.date, let start = request.secondOfDay,
                  let first = entries.first(where: { $0.kind == "note" && $0.text.hasPrefix("step: looking ") }),
                  let end = first.secondOfDay else { return [:] }
            let lower = minute.addingTimeInterval(Double(start % 60))
            let upper = lower.addingTimeInterval(Double((end - start + 86_400) % 86_400 + 1))
            let candidates = steps.filter {
                $0.step == 1 && $0.time >= lower && $0.time < upper && $0.historyLine == first.text
            }
            guard candidates.count == 1, let uuid = UUID(uuidString: candidates[0].task) else { return [:] }
            id = uuid
        }
        let matches = records.filter { $0.id == id && $0.original == request.text && $0.model == chat.modelName }
        guard matches.count == 1 else { return [:] }
        var recovered = [Int: String]()
        for entry in entries {
            guard let ask = entry.legacyQuestion, let count = ask.characters else { continue }
            let events = matches[0].events.filter { $0.question == ask.question && $0.words.count == count }
            if events.count == 1 { recovered[entry.id] = events[0].words }
        }
        return recovered
    }

    /// Leave all messages in place. A blank name restores the automatic title.
    func rename(_ chat: Section, to name: String) -> Bool {
        do {
            let text = try String(contentsOf: file, encoding: .utf8)
            var chunks = text.components(separatedBy: "\n## ")
            let offset = chat.id + 1
            guard offset > 0, chunks.indices.contains(offset),
                  section(chat.id, chunks[offset]) == chat else { return false }
            var lines = chunks[offset].components(separatedBy: "\n")
            if chat.customTitle != nil, let index = lines.dropFirst().firstIndex(where: { $0.hasPrefix(Self.namePrefix) }) {
                lines.remove(at: index)
            }
            let clean = name.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(100)
            if !clean.isEmpty { lines.insert(Self.namePrefix + clean, at: 1) }
            chunks[offset] = lines.joined(separator: "\n")
            try chunks.joined(separator: "\n## ").write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return true
        } catch { return false }
    }

    /// Remove exactly the selected section. Only explicit, unshared run IDs
    /// authorize deleting side data. Text, model names and dates are not IDs.
    @discardableResult
    func delete(_ chat: Section) -> Bool {
        typealias Edit = (file: URL, old: Data, new: Data)
        var applied: [Edit] = []
        do {
            let original = try PrivateDocument.read(file)
            guard let text = String(data: original, encoding: .utf8) else { return false }
            var chunks = text.components(separatedBy: "\n## ")
            guard chat.id >= 0, chat.id < chunks.count - 1,
                  section(chat.id, chunks[chat.id + 1]) == chat else { return false }
            chunks.remove(at: chat.id + 1)
            var edits: [Edit] = []
            let elsewhere = Set(chunks.dropFirst().flatMap { section(0, $0).runIDs })
            let exclusive = chat.runIDs.subtracting(elsewhere)
            if !exclusive.isEmpty {
                let tasks = TaskStore(besideHistory: file).file
                let data = try PrivateDocument.read(tasks)
                if !data.isEmpty {
                    // Preserve fields belonging to other, possibly newer tasks.
                    guard var records = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return false }
                    var found = Set<UUID>()
                    let previousCount = records.count
                    try records.removeAll { record in
                        guard let value = record["id"] as? String, let id = UUID(uuidString: value),
                              exclusive.contains(id) else { return false }
                        guard found.insert(id).inserted else { throw CocoaError(.fileReadCorruptFile) }
                        return true
                    }
                    if previousCount != records.count {
                        edits.append((tasks, data, try JSONSerialization.data(withJSONObject: records)))
                    }
                }
                let timing = StepLog(besideHistory: file).file
                let bytes = try PrivateDocument.read(timing)
                guard let lines = String(data: bytes, encoding: .utf8) else { return false }
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                // Keep unknown event types, malformed lines and the trailing newline.
                let kept = lines.components(separatedBy: "\n").filter { line in
                    guard let step = try? decoder.decode(StepRecord.self, from: Data(line.utf8)) else { return true }
                    return step.event != "step" || UUID(uuidString: step.task).map(exclusive.contains) != true
                }
                let trimmed = Data(kept.joined(separator: "\n").utf8)
                if trimmed != bytes { edits.append((timing, bytes, trimmed)) }
            }
            edits.append((file, original, Data(chunks.joined(separator: "\n## ").utf8)))
            for edit in edits {
                guard try PrivateDocument.read(edit.file) == edit.old else { throw CocoaError(.fileWriteUnknown) }
                try PrivateDocument.replace(edit.file, data: edit.new)
                applied.append(edit)
            }
            for run in exclusive where !TaskRecording.clear(besideHistory: file, taskID: run) {
                throw CocoaError(.fileWriteUnknown)
            }
            if chat.lines.first == currentSession.map({ "Session: " + $0.uuidString }) { endSession() }
            return true
        } catch {
            // Do not overwrite another writer's changes while rolling back.
            for edit in applied.reversed() where (try? PrivateDocument.read(edit.file)) == edit.new {
                try? PrivateDocument.replace(edit.file, data: edit.old)
            }
            return false
        }
    }

    /// Deletes everything written so far: History.md and the step timings kept beside it
    /// (steps.jsonl), so "clear all history" leaves no record of when or with which model a task ran.
    @discardableResult
    func clear() -> Bool {
        endSession()
        // Both are tried even if the first fails.
        return [file, StepLog(besideHistory: file).file, TaskStore(besideHistory: file).file].map { item in
            do {
                try FileManager.default.removeItem(at: item)
                return true
            } catch CocoaError.fileNoSuchFile {
                return true
            } catch { return false }
        }.allSatisfy { $0 }
    }

    private func oneLine(_ text: String) -> String {
        String(text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).joined(separator: " ↵ ").prefix(2000))
    }

    private func append(_ text: String) {
        PrivateLog.append(Data(text.utf8), to: file, header: "# Wingsuit history\n")
    }
}
