import AppKit
import Observation
import WingsuitKernel

/// An explicit, one-task recording. Images come from the same observation as
/// the runner. No new capture, application inventory, audio or provider packets.
struct RecordedTask: Codable, Sendable {
    struct Control: Codable, Sendable {
        let role: String
        let label: String
        let center: CGPoint
        let area: String
        let focused: Bool
        let placeholder: String
        let toggleState: Executor.ToggleState?

        init(_ mark: Executor.Mark) {
            role = mark.role
            label = mark.label
            center = mark.center
            area = mark.area.rawValue
            focused = mark.focused
            placeholder = mark.placeholder
            toggleState = mark.toggleState
        }

        var mark: Executor.Mark {
            .init(role: role, label: label, center: center, toggleState: toggleState, area: ControlArea(rawValue: area) ?? .unknown,
                  focused: focused, placeholder: placeholder)
        }
    }
    struct Gate: Codable, Sendable {
        let input: ConsequenceGate.Input
        let decision: ConsequenceGate.Decision
    }
    struct Verification: Codable, Sendable {
        let model: String
        let seconds: Double
        let detail: String
    }
    struct Tool: Codable, Sendable {
        let number: Int
        let id: String
        let name: String
        let arguments: String
        let result: String
        let seconds: Double
        let interrupted: Bool
        let gates: [Gate]
        var research: Research.Proof?
        var call: ToolCall { ToolCall(id: id, name: name, arguments: Data(arguments.utf8)) }
    }
    struct Step: Codable, Sendable {
        let picture: Int
        let frame: CGRect
        let scale: CGFloat
        let controls: [Control]
        let app: String
        let model: String
        let driver: Bool
        // Optional so recordings from earlier builds replay without guessing.
        var preparatoryLaunch: Bool?
        var reviewedEvent: Int?
        var detail: String?
        var modelSeconds: Double?
        var tools = [Tool]()
        var corrections = [String]()
        var afterTool: [Int]?
        var verification: Verification?
        var contextRestart: Bool?
        var reply: String?
        var paused = false
        var truncated = false
        var dropped = 0
    }
    var version = 1
    /// Bind a saved replay to its task and its own folder. Older recordings
    /// without a binding are never matched by request text or date.
    var taskID: UUID?
    var recordingID: UUID?
    var started = Date()
    let request: String
    let model: String
    let source: String
    var resumed: TaskRecord?
    var finalPhase: TaskRecord.Phase?
    var finalStates: [TaskRecord.Status]?
    var updates = [String]()
    var steps = [Step]()
    var stopped = false
    var problem: String?
    var ended: Date?
    var tools: [Tool] { steps.flatMap(\.tools) }
}

/// One-shot consent intentionally does not survive a relaunch. UserDefaults
/// and the assistant's settings tool cannot turn it on.
@MainActor @Observable
final class RecordingConsent {
    static let shared = RecordingConsent()
    var armed = false
    var status: String?
}

@MainActor
final class TaskRecording {
    static func root(besideHistory file: URL) -> URL {
        file.deletingLastPathComponent().appending(path: "TaskReplays", directoryHint: .isDirectory)
    }

    static func start(besideHistory file: URL, request: String, choice: ModelChoice,
                      consent: RecordingConsent = .shared) -> TaskRecording? {
        guard consent.armed else { return nil }
        consent.armed = false
        do {
            let folder = root(besideHistory: file)
            let manager = FileManager.default
            if !manager.fileExists(atPath: folder.path) {
                try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let fd = open(folder.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            defer { close(fd) }
            let name = UUID().uuidString
            guard fchmod(fd, 0o700) == 0, mkdirat(fd, name, 0o700) == 0 else { throw CocoaError(.fileWriteNoPermission) }
            consent.status = "Recording this task on this Mac."
            return TaskRecording(folder: folder.appending(path: name, directoryHint: .isDirectory),
                                 trace: RecordedTask(request: request, model: choice.model, source: choice.source),
                                 consent: consent)
        } catch {
            consent.status = "Couldn’t create a private recording. No task was saved."
            return nil
        }
    }

    /// A chat deletion only removes files named in that task's own recording.
    /// Clearing all history also clears unlinked and interrupted recordings.
    @discardableResult static func clear(besideHistory file: URL, taskID: UUID? = nil) -> Bool {
        if taskID == nil {
            RecordingConsent.shared.armed = false
            RecordingConsent.shared.status = nil
        }
        let root = root(besideHistory: file)
        let manager = FileManager.default
        guard manager.fileExists(atPath: root.path) else { return true }
        do {
            let parent = open(root.path, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
            guard parent >= 0 else { return false }
            defer { close(parent) }
            let children = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            for child in children where UUID(uuidString: child.lastPathComponent) != nil {
                let fd = openat(parent, child.lastPathComponent, O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC)
                if fd < 0, taskID != nil { continue }
                guard fd >= 0 else { return false }
                defer { close(fd) }
                var pictures: Set<String>?
                if let taskID {
                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .iso8601
                    guard let data = try? PrivateDocument.read(child.appending(path: "task.json"), limit: 16 * 1024 * 1024),
                          let trace = try? decoder.decode(RecordedTask.self, from: data),
                          trace.version == 1, trace.taskID == taskID,
                          trace.recordingID == UUID(uuidString: child.lastPathComponent),
                          trace.resumed == nil || trace.resumed?.id == taskID,
                          (1...100).contains(trace.steps.count),
                          trace.steps.enumerated().allSatisfy({ $0.element.picture == $0.offset + 1 }) else { continue }
                    pictures = Set(trace.steps.map { "step-\($0.picture).jpg" })
                }
                // Leave anything the owner placed beside a recording untouched.
                let files = try manager.contentsOfDirectory(atPath: child.path)
                for name in files where name == "review.json" ||
                    (pictures?.contains(name) ?? (name.wholeMatch(of: /step-[0-9]+\.jpg/) != nil)) {
                    guard unlinkat(fd, name, 0) == 0 else { return false }
                }
                // Keep the binding until the last unlink so a failure can be retried.
                if files.contains("task.json"), unlinkat(fd, "task.json", 0) != 0 { return false }
                _ = unlinkat(parent, child.lastPathComponent, AT_REMOVEDIR)
            }
            return true
        } catch { return false }
    }

    let folder: URL
    private let consent: RecordingConsent
    private var trace: RecordedTask
    private var gates = [RecordedTask.Gate]()
    private var article: Research.Proof?
    private var count = 0
    private var bytes = 0
    private var failed = false
    private var redactions = [String: String]()

    private init(folder: URL, trace: RecordedTask, consent: RecordingConsent) {
        self.folder = folder
        self.trace = trace
        self.consent = consent
    }

    private func save(_ data: Data, _ filename: String) {
        guard !failed else { return }
        do {
            // Each file is created once. Directory and file modes apply from creation.
            let path = folder.appending(path: filename).path
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try output.write(contentsOf: data)
            try output.close()
        } catch { abort() }
    }

    private func abort() {
        failed = true
        consent.status = "Recording stopped. The task was too large or couldn’t be saved. Clear History removes partial files."
    }

    func step(seen: Sighting, marks: [Executor.Mark], model: String, driver: Bool, app: String = "Recorded app",
              preparatoryLaunch: Bool = false, reviewedEvent: Int? = nil) {
        guard !failed, trace.ended == nil else { return }
        bytes += seen.jpeg.count
        guard !seen.jpeg.isEmpty, bytes <= 96 * 1024 * 1024, trace.steps.count < 100 else { abort(); return }
        let index = trace.steps.count + 1
        save(seen.jpeg, "step-\(index).jpg")
        trace.steps.append(.init(picture: index, frame: seen.frame, scale: seen.scale,
                                 controls: marks.map(RecordedTask.Control.init), app: app, model: model, driver: driver,
                                 preparatoryLaunch: preparatoryLaunch ? true : nil, reviewedEvent: reviewedEvent))
    }

    private func update(_ edit: (inout RecordedTask.Step) -> Void) {
        guard !failed, trace.ended == nil, let i = trace.steps.indices.last else { return }
        edit(&trace.steps[i])
    }

    func model(seconds: Double, detail: String) {
        update { $0.detail = detail; $0.modelSeconds = seconds }
    }

    func verification(model: String, seconds: Double, detail: String) {
        update { $0.verification = .init(model: model, seconds: seconds, detail: detail) }
    }

    func contextRestart() { update { $0.contextRestart = true } }

    func resume(_ saved: TaskRecord) {
        guard saved.resumable, saved.original == trace.request else { return }
        trace.resumed = saved
    }

    func gate(_ input: ConsequenceGate.Input, _ decision: ConsequenceGate.Decision) {
        gates.append(.init(input: input, decision: decision))
    }

    /// Never retain the web area's other text or query parameters.
    func researchPage(_ proof: Research.Proof?) { article = proof }

    func correction(_ words: String, afterAction: Bool = false) {
        if trace.steps.isEmpty { trace.updates.append(words) }
        else {
            update {
                $0.corrections.append(words)
                $0.afterTool = ($0.afterTool ?? []) + [$0.tools.count + (afterAction ? 1 : 0)]
            }
        }
    }

    func tool(_ call: ToolCall, result: ToolResult?, seconds: Double, interrupted: Bool) {
        var receipt = result?.text ?? "Not run: missing receipt."
        if call.name == "ask_owner" && receipt.hasPrefix("The owner answered") { receipt = "The owner answered." }
        if call.name == "ask_owner" && receipt.hasPrefix("Already answered:") { receipt = "Already answered: [private]." }
        if call.name == "look_camera" {
            if receipt.hasPrefix("Camera observation") { receipt = "Camera observation withheld." }
            if receipt.hasPrefix("Unverified:") { receipt = "Unverified: camera view unclear." }
        }
        let arguments = sanitized(call)
        count += 1
        let tool = RecordedTask.Tool(number: count, id: call.id, name: call.name, arguments: arguments,
                                     result: receipt, seconds: seconds, interrupted: interrupted, gates: gates,
                                     research: call.name == "research" ? article : nil)
        article = nil
        gates.removeAll()
        update { $0.tools.append(tool) }
    }

    /// Avoid making an extra copy of typed values and commands. Equal values
    /// keep the same opaque label so duplicate-write checks still work.
    private func sanitized(_ call: ToolCall) -> String {
        guard var object = try? JSONSerialization.jsonObject(with: call.arguments) as? [String: Any] else { return "{}" }
        for key in ["requested_command", "text", "html", "value"] {
            guard let value = object[key] as? String, key != "value" || call.name == "wingsuit_settings" else { continue }
            let replacement = redactions[value] ?? "[private \(redactions.count + 1)]"
            redactions[value] = replacement
            object[key] = replacement
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    func reply(_ reply: AgentReply) {
        update {
            $0.reply = reply.text
            $0.paused = reply.paused
            $0.truncated = reply.truncated
            $0.dropped = reply.droppedCalls
        }
    }

    func stopped() { trace.stopped = true }

    func finish(problem: String?, task: TaskRecord? = nil) {
        guard !failed, trace.ended == nil else { return }
        trace.ended = Date()
        trace.problem = problem
        trace.taskID = task?.id
        trace.recordingID = UUID(uuidString: folder.lastPathComponent)
        trace.finalPhase = task?.phase
        trace.finalStates = task?.parts.map(\.status)
        guard !trace.steps.isEmpty else {
            consent.status = "No model steps were recorded."
            _ = rmdir(folder.path)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let json = try? encoder.encode(trace), json.count <= 16 * 1024 * 1024 else { abort(); return }
        save(json, "task.json")
        if !failed { consent.status = "Task saved on this Mac." }
    }
}
