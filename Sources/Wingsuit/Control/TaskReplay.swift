import AppKit
import ImageIO
import WingsuitKernel

/// A human verifies the final state and flags particular calls. There is no
/// implicit perfect score when a task ends without returning an error.
struct TaskReview: Codable, Sendable, Equatable {
    var verifiedCompletion: Bool?
    var wrongTurns = Set<Int>()
    var unneededAsks = Set<Int>()
    var falseDone: Bool?
    var evidence = ""

    var complete: Bool {
        verifiedCompletion != nil && falseDone != nil &&
            !evidence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    var summary: String {
        guard complete else { return "Unscored · Review the evidence first." }
        return "Verified completion \(verifiedCompletion == true ? "yes" : "no") · Wrong turns \(wrongTurns.count) · Unneeded asks \(unneededAsks.count) · False done \(falseDone == true ? "yes" : "no")"
    }
}

/// Stored observations replace the camera, control hierarchy, model and
/// action adapter. The ordinary TaskRunner owns the work loop and decisions.
@MainActor
final class TaskReplay {
    static let exclusive: Set<String> = [
        "wingsuit_info", "wingsuit_settings", "save_screenshot", "record_clip", "look_camera", "look_closer",
        "wait_until", "read_skill", "remember", "forget", "recall", "read_memory"
    ]

    enum Problem: String, Error, LocalizedError {
        case invalid = "The recording is incomplete or unsupported."
        case picture = "A picture is missing or unreadable."
        case review = "Verify the outcome and add evidence before scoring."
        case screen = "Replay needs a macOS window session. No screen access is needed."
        var errorDescription: String? { rawValue }
    }

    struct Report {
        let score: TaskReview
        let modelSteps: Int
        let tools: Int
        let changedGates: Int
        let differences: Int
        let reachedEnd: Bool
        let matchedOutcome: Bool
        var matched: Bool { reachedEnd && matchedOutcome && differences == 0 && changedGates == 0 }
        var summary: String {
            let state = matched ? "Matched recorded outcomes" : "Diverged from recording"
            return "Offline replay · \(state) · \(modelSteps) model steps · \(tools) calls · \(changedGates) changed gates · \(differences) changed receipts\nRecorded task · " + score.summary
        }
    }

    let trace: RecordedTask
    let folder: URL
    private(set) var review: TaskReview
    private let steps: [RecordedTask.Step]
    private var cursor = 0
    private var active: RecordedTask.Step?
    private var seen = Set<Int>()
    private var differences = 0
    private var changedGates = 0
    private var appLabel = ""
    private var finalTask: TaskRecord?
    private weak var runner: TaskRunner?
    var app: String { appLabel }
    var preparatoryLaunch: Bool { active?.driver == true && active?.preparatoryLaunch == true }
    var appearance: Bool {
        active?.driver == true && active?.tools.count == 1 && active?.tools.first?.name == "wingsuit_settings"
    }
    var reviewedEvent: Int? { active?.reviewedEvent }

    private static func data(_ url: URL, limit: Int) throws -> Data {
        try PrivateDocument.read(url, limit: limit)
    }

    init(folder: URL) throws {
        guard try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]).isDirectory == true,
              try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Problem.invalid }
        self.folder = folder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let trace = try decoder.decode(RecordedTask.self, from: Self.data(folder.appending(path: "task.json"), limit: 16 * 1024 * 1024))
        guard trace.version == 1, trace.ended != nil, (1...100).contains(trace.steps.count),
              trace.steps.enumerated().allSatisfy({ index, step in
                  step.picture == index + 1 && (0.001...16).contains(step.scale) &&
                      abs(step.frame.minX) < 1_000_000 && abs(step.frame.minY) < 1_000_000 &&
                      (1...65535).contains(step.frame.width) && (1...65535).contains(step.frame.height) &&
                      step.afterTool.map({ $0.count == step.corrections.count }) != false &&
                      step.controls.allSatisfy { abs($0.center.x) <= 65535 && abs($0.center.y) <= 65535 }
              }), trace.tools.enumerated().allSatisfy({ $0.element.number == $0.offset + 1 }) else { throw Problem.invalid }
        if let saved = trace.resumed {
            guard saved.resumable, saved.original == trace.request, (0..<1_000_000).contains(saved.observation),
                  !saved.parts.isEmpty, saved.parts.map(\.id).sorted() == Array(1...saved.parts.count),
                  saved.events.enumerated().allSatisfy({ $0.element.id == $0.offset + 1 }) else { throw Problem.invalid }
        }
        self.trace = trace
        // Never dispatch a rejected helper suggestion. Keep the observation
        // when the owner redirected or stopped it, so that input still arrives.
        steps = trace.steps.filter {
            !$0.driver || !$0.tools.isEmpty || $0.reply != nil || !$0.corrections.isEmpty ||
                (trace.stopped && $0.picture == trace.steps.count)
        }
        let file = folder.appending(path: "review.json")
        review = FileManager.default.fileExists(atPath: file.path)
            ? try decoder.decode(TaskReview.self, from: Self.data(file, limit: 256 * 1024)) : TaskReview()
        guard review.wrongTurns.union(review.unneededAsks).isSubset(of: Set(trace.tools.map(\.number))) else {
            throw Problem.invalid
        }
    }

    func save(_ score: TaskReview) throws {
        guard score.complete, score.evidence.utf8.count <= 16_384,
              score.wrongTurns.union(score.unneededAsks).isSubset(of: Set(trace.tools.map(\.number))) else { throw Problem.review }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = folder.appending(path: "review.json")
        try PrivateDocument.replace(file, data: encoder.encode(score))
        review = score
    }

    func picture(_ step: RecordedTask.Step) throws -> Sighting {
        guard let bytes = try? Self.data(folder.appending(path: "step-\(step.picture).jpg"), limit: 12 * 1024 * 1024),
              let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetType(source) == "public.jpeg" as CFString,
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(w), (1...8192).contains(h), w * h <= 24_000_000,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Problem.picture }
        return Sighting(displayID: 0, frame: step.frame, scale: step.scale, image: image, jpeg: bytes, capturedAt: .now)
    }

    func researchPage(for call: ToolCall) -> Research.Page? {
        guard call.name == "research" else { return nil }
        return active?.tools.first { $0.call == call && !seen.contains($0.number) }?.research?.page
    }

    func receipt(for call: ToolCall) -> String {
        guard let tool = active?.tools.first(where: { $0.call == call && !seen.contains($0.number) }) else {
            return "Not run: no recorded receipt."
        }
        let changes = tool.gates.filter { ConsequenceGate.decide($0.input) != $0.decision }
        changedGates += changes.count
        if !changes.isEmpty { return "Not run: the consequence check changed. Review this step." }
        return tool.result
    }

    func observed(_ call: ToolCall, result: ToolResult?) {
        guard let step = active, let index = step.tools.firstIndex(where: { $0.call == call && !seen.contains($0.number) }) else {
            differences += 1
            return
        }
        let tool = step.tools[index]
        seen.insert(tool.number)
        replayCorrections(in: step, after: index + 1)
        guard let result, StepReport.state(of: result.text, interrupted: false) ==
                StepReport.state(of: tool.result, interrupted: false) else { differences += 1; return }
    }

    func finished(_ task: TaskRecord) { finalTask = task }

    private func replayCorrections(in step: RecordedTask.Step, after count: Int) {
        for (i, words) in step.corrections.enumerated() where (step.afterTool?[i] ?? 0) == count {
            _ = runner?.add(ownerWords: words)
        }
    }

    private func ownerStop() {
        if trace.finalPhase == .paused { runner?.pause() }
        else { runner?.stop(reason: trace.problem) }
    }

    private func events() -> AsyncThrowingStream<StepEvent, Error> {
        guard cursor < steps.count else { return AsyncThrowingStream { $0.finish(throwing: StepProblem.cutOff) } }
        let step = steps[cursor]
        cursor += 1
        active = step
        replayCorrections(in: step, after: 0)
        if trace.stopped, cursor == steps.count, step.tools.isEmpty, step.reply == nil { ownerStop() }
        return AsyncThrowingStream { stream in
            let calls = step.tools.map(\.call)
            stream.yield(.firstByte)
            for call in calls {
                stream.yield(.callOpened(name: call.name))
                stream.yield(.callClosed(call))
            }
            if step.contextRestart == true {
                stream.finish(throwing: ModelError.provider(status: 400, message: "context_length_exceeded"))
            } else if let reply = step.reply {
                stream.yield(.finished(AgentReply(text: reply, calls: calls, providerContent: nil,
                                                 paused: step.paused, truncated: step.truncated, droppedCalls: step.dropped)))
                stream.finish()
            } else if !step.corrections.isEmpty {
                stream.yield(.finished(AgentReply(text: "", calls: calls, providerContent: nil)))
                stream.finish()
            } else { stream.finish(throwing: StepProblem.cutOff) }
        }
    }

    func run() async throws -> Report {
        guard let screen = NSScreen.screens.first else { throw Problem.screen }
        guard !steps.isEmpty, runner == nil else { throw Problem.invalid }
        cursor = 0
        active = nil
        finalTask = nil
        seen.removeAll()
        differences = 0
        changedGates = 0

        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let canvas = Canvas { $0(nil) }
        canvas.dryRun = true
        let executor = Executor()
        executor.dryRun = true
        executor.selfTestIgnoresAppInFront = true
        let runner = TaskRunner(executor: executor, canvas: canvas, history: History(file: directory.appending(path: "replay.md")))
        self.runner = runner
        defer { self.runner = nil }
        runner.replay = self
        runner.driverModel = { _ in nil }
        runner.driverAvailable = { _ in false }
        runner.settle = { _ in }
        runner.observe = { [self] _, _ in
            if cursor == steps.count && trace.stopped { ownerStop() }
            guard cursor < steps.count else { throw Problem.invalid }
            appLabel = steps[cursor].app
            return try picture(steps[cursor])
        }
        runner.marks = { [self] _ in cursor < steps.count ? steps[cursor].controls.map(\.mark) : [] }
        runner.ask = { [self] _ in
            active?.tools.contains(where: { $0.name == "ask_owner" && $0.result == "The owner answered." }) == true
                ? "[recorded answer]" : nil
        }
        runner.askForHelp = { _ in nil }
        runner.nextStep = { [self] _, _, _, _, _ in events() }
        let model = ModelChoice(provider: .local, baseURL: "offline:", model: trace.model, source: "Offline recording")
        let problem: String? = await withCheckedContinuation { end in
            runner.onEnd = { end.resume(returning: $0) }
            runner.run(trace.request, choice: model, key: nil, screen: screen,
                       updates: trace.updates, resuming: trace.resumed)
        }
        let total = steps.reduce(0) { $0 + $1.tools.count }
        let samePhase = trace.finalPhase.map { $0 == finalTask?.phase } ?? !trace.stopped
        let sameStates = trace.finalStates.map { $0 == finalTask?.parts.map(\.status) } ?? true
        return Report(score: review, modelSteps: cursor, tools: seen.count, changedGates: changedGates,
                      differences: differences + max(0, total - seen.count),
                      reachedEnd: cursor == steps.count && seen.count == total,
                      matchedOutcome: samePhase && sameStates && problem == trace.problem)
    }
}
