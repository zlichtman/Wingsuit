import Foundation
import Synchronization
import WingsuitKernel

/// LM Studio on this Mac: its own list of models, and the one step that gets a chosen model ready
/// (`ready`). Every path that talks to a model in LM Studio goes through that step first: picking
/// the model, the warm-up when the wings rise, the start of a task, a chat answer, and the model
/// test. It starts LM Studio's server when it is closed, uses a model that is already loaded as it
/// is (never reloading it), loads the model with Wingsuit's settings only when it is not loaded,
/// checks that it really loaded, and never unloads another model unless the owner clicks to.
enum LMStudio {
    /// Replaces LM Studio's command-line tool in self-tests (a stand-in that talks to a stand-in
    /// server). When set, it is the only tool used, so a test never reaches the real LM Studio.
    nonisolated(unsafe) static var toolOverride: URL?

    /// LM Studio's command-line tool, where LM Studio installs it.
    static var tool: URL? {
        let url = toolOverride ?? FileManager.default.homeDirectoryForCurrentUser.appending(path: ".lmstudio/bin/lms")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Whether a choice is a model served by LM Studio on this Mac.
    static func serves(_ choice: ModelChoice) -> Bool {
        choice.provider == .local && (choice.source == "LM Studio" || choice.baseURL.contains(":1234"))
    }

    /// Whether the server answers, within half a second.
    static func isUp(_ baseURL: String) async -> Bool {
        guard let request = try? ModelClient.request(provider: .local, baseURL: baseURL, key: nil, path: "/models", timeout: 0.5),
              let (_, response) = try? await ModelClient.send(request) else { return false }
        return (response as? HTTPURLResponse)?.statusCode == 200
    }

    // MARK: - LM Studio's own list

    /// One model in LM Studio's own list.
    struct Model: Sendable, Equatable {
        var key: String
        var name: String
        var bytes: Int64
        /// "llm", "embedding" and so on, as LM Studio says.
        var kind: String
        var vision: Bool
        var tools: Bool
        /// The identifiers of its loaded copies; empty when it is not loaded.
        var loaded: [String]
        var offersLowFromHigh = false
        var offersOff = false

        /// Tool-capable chat models can work from screenshots or text control descriptions.
        var canControl: Bool { kind == "llm" && tools }
        var isLoaded: Bool { !loaded.isEmpty }

        /// "18 GB", for the loading line.
        var sizeText: String {
            guard bytes > 0 else { return "" }
            let gigabytes = Double(bytes) / 1e9
            if gigabytes >= 10 { return "\(Int(gigabytes.rounded())) GB" }
            if gigabytes >= 1 { return String(format: "%.1f GB", gigabytes) }
            return "\(max(1, Int((Double(bytes) / 1e6).rounded()))) MB"
        }
    }

    /// This is a per-step request hint. Never change the loaded model or the
    /// owner's preferences. A server can advertise an option its chat API rejects.
    enum StepEffort {
        private struct Inventory: Sendable {
            var advertised = Set<String>()
            var ready = [Model]()
            var refused = Set<String>()
        }
        private static let servers = Mutex<[String: Inventory]>([:])

        static func record(_ models: [Model], baseURL: String) {
            let eligible = Set(models.filter { $0.canControl && $0.offersLowFromHigh }.map(\.key))
            servers.withLock {
                $0[baseURL, default: Inventory()].advertised = eligible
                $0[baseURL, default: Inventory()].ready = models.filter { $0.canControl && $0.isLoaded }
            }
        }

        static func loaded(_ choice: ModelChoice) -> Model? {
            guard serves(choice) else { return nil }
            return servers.withLock { $0[choice.baseURL]?.ready.first { $0.key == choice.model } }
        }

        static func requestsLow(_ choice: ModelChoice) -> Bool {
            guard choice.provider == .local, choice.source == "LM Studio" else { return false }
            return servers.withLock {
                guard let inventory = $0[choice.baseURL] else { return false }
                return inventory.advertised.contains(choice.model) && !inventory.refused.contains(choice.model)
            }
        }

        static func refused(_ choice: ModelChoice) {
            servers.withLock { _ = $0[choice.baseURL, default: Inventory()].refused.insert(choice.model) }
        }
    }

    /// Where LM Studio's own interface lives, from the address its OpenAI-style one uses.
    static func root(of baseURL: String) -> String {
        var root = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if root.hasSuffix("/v1") { root.removeLast(3) }
        return root
    }

    /// LM Studio's own list: every model it has downloaded, with what it can do and whether it is
    /// loaded. Throws when the server does not answer or the list cannot be read.
    static func models(baseURL: String, timeout: TimeInterval = 3) async throws -> [Model] {
        guard ProviderKind.local.accepts(baseURL: baseURL) else { throw ModelError.unreadable }
        // The current interface first, then the one before it (LM Studio 0.3).
        for path in ["/api/v1/models", "/api/v0/models"] {
            guard let url = URL(string: root(of: baseURL) + path) else { continue }
            let request = URLRequest(url: url, timeoutInterval: timeout)
            let (data, response) = try await ModelClient.send(request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
            if let list = parse(data) {
                StepEffort.record(list, baseURL: baseURL)
                ModelVision.record(list.filter { $0.kind == "llm" }.map { ($0.key, $0.vision) }, baseURL: baseURL)
                return list
            }
        }
        throw ModelError.unreadable
    }

    /// Reads either version of LM Studio's list. Nil when it is neither.
    static func parse(_ data: Data) -> [Model]? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let entries = object["models"] as? [[String: Any]] {
            return entries.compactMap { entry in
                guard let key = entry["key"] as? String else { return nil }
                let capabilities = entry["capabilities"] as? [String: Any] ?? [:]
                let reasoning = capabilities["reasoning"] as? [String: Any]
                let options = reasoning?["allowed_options"] as? [String] ?? []
                let effort = reasoning?["default"] as? String ?? ""
                let instances = entry["loaded_instances"] as? [[String: Any]] ?? []
                return Model(key: key, name: entry["display_name"] as? String ?? key,
                             bytes: (entry["size_bytes"] as? NSNumber)?.int64Value ?? 0,
                             kind: entry["type"] as? String ?? "",
                             vision: capabilities["vision"] as? Bool ?? false,
                             tools: capabilities["trained_for_tool_use"] as? Bool ?? false,
                             loaded: instances.map { $0["id"] as? String ?? key },
                             offersLowFromHigh: options.contains("low") && ["high", "xhigh", "max"].contains(effort),
                             offersOff: options.contains("off"))
            }
        }
        if let entries = object["data"] as? [[String: Any]], entries.allSatisfy({ $0["type"] != nil }) {
            // LM Studio 0.3: "vlm" is a chat model that sees pictures.
            return entries.compactMap { entry in
                guard let key = entry["id"] as? String else { return nil }
                let type = entry["type"] as? String ?? ""
                return Model(key: key, name: key, bytes: 0,
                             kind: type == "vlm" ? "llm" : type, vision: type == "vlm",
                             tools: (entry["capabilities"] as? [String] ?? []).contains("tool_use"),
                             loaded: entry["state"] as? String == "loaded" ? [key] : [])
            }
        }
        return nil
    }

    /// The models Wingsuit can work with, for the picker: loaded ones first, then LM Studio's order.
    static func usable(_ list: [Model]) -> [Model] {
        let usable = list.filter(\.canControl)
        return usable.filter(\.isLoaded) + usable.filter { !$0.isLoaded }
    }

    // MARK: - What can go wrong

    /// Why a model could not be got ready, in words for the owner.
    enum Problem: Error, Equatable, LocalizedError {
        /// The server does not answer and there is no command-line tool to start it with.
        case notInstalled
        case didNotStart
        case notFound(String)
        /// The server does not list it as a chat model with tool support.
        case unsuitable(String)
        /// Not enough memory to load it; `inTheWay` are the other models loaded now.
        case noMemory(String, inTheWay: [Model])
        case timedOut(String)
        case failed(String, detail: String)

        var line: String {
            switch self {
            case .notInstalled:
                "LM Studio isn\u{2019}t running, and its lms tool wasn\u{2019}t found to start it. Open LM Studio and try again."
            case .didNotStart:
                "LM Studio didn\u{2019}t start. Open it and try again."
            case .notFound(let model):
                "LM Studio doesn\u{2019}t have \(model). Choose another model."
            case .unsuitable(let model):
                "LM Studio doesn’t list \(model) as a chat model with tool support. Choose another model."
            case .noMemory(let model, let inTheWay):
                inTheWay.isEmpty
                    ? "There isn\u{2019}t enough memory to load \(model). Quit some apps and try again."
                    : "There isn\u{2019}t enough memory to load \(model) while \(LMStudio.listed(inTheWay.map(\.name))) \(inTheWay.count == 1 ? "is" : "are") loaded."
            case .timedOut(let model):
                "Loading \(model) took too long. Try again."
            case .failed(let model, let detail):
                "LM Studio couldn\u{2019}t load \(model): \(detail)"
            }
        }

        var errorDescription: String? { line }
    }

    /// "A", "A and B", "A, B and C", for a line that names models.
    static func listed(_ names: [String]) -> String {
        guard names.count > 2, let last = names.last else { return names.joined(separator: " and ") }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    /// What a failed `lms load` printed, read as a reason.
    static func problem(loading name: String, output: String, inTheWay: [Model]) -> Problem {
        let text = clean(output)
        let lowered = text.lowercased()
        if ["insufficient", "not enough memory", "out of memory", "overload", "guardrail"].contains(where: lowered.contains) {
            return .noMemory(name, inTheWay: inTheWay)
        }
        if ["no model found", "cannot find", "could not find", "not found", "no models match"].contains(where: lowered.contains) {
            return .notFound(name)
        }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var detail = lines.last(where: { $0.lowercased().contains("error") }) ?? lines.last ?? ""
        if detail.lowercased().hasPrefix("error:") { detail = String(detail.dropFirst(6)).trimmingCharacters(in: .whitespaces) }
        if detail.count > 160 { detail = String(detail.prefix(159)) + "\u{2026}" }
        return .failed(name, detail: detail.isEmpty ? "it didn\u{2019}t load." : detail)
    }

    /// The tool's output without colours and progress-bar redraws.
    static func clean(_ output: String) -> String {
        output.replacing(#/\x1B\[[0-?]*[ -\/]*[@-~]/#, with: "")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    // MARK: - Getting a model ready

    /// One "get ready" for one model, shared by everyone who asks while it runs, so the warm-up and
    /// a task that starts during it wait for the same load instead of starting a second one.
    @MainActor
    private final class Job {
        var line: String? {
            didSet {
                LMStudioActivity.shared.line = line
                for watcher in watchers.values { watcher(line) }
            }
        }
        var finished = false
        var problem: Problem?
        /// What it did, for History; nil when the model was ready already.
        var note: String?
        private var watchers: [UUID: @MainActor (String?) -> Void] = [:]
        var hasWaiters: Bool { !waiters.isEmpty }
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]

        func finish(note: String?, problem: Problem?) {
            self.note = note
            self.problem = problem
            finished = true
            line = nil
            watchers = [:]
            for waiter in waiters.values {
                if let problem { waiter.resume(throwing: problem) } else { waiter.resume() }
            }
            waiters = [:]
        }

        /// Waits for the job, passing on its lines. Stop ends the wait at once; the job itself
        /// goes on, so the model is ready next time.
        func wait(onLine: @escaping @MainActor (String?) -> Void) async throws -> String? {
            if !finished {
                let token = UUID()
                watchers[token] = onLine
                if let line { onLine(line) }
                defer {
                    watchers[token] = nil
                    onLine(nil)
                }
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                        if Task.isCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            waiters[token] = continuation
                        }
                    }
                } onCancel: {
                    Task { @MainActor in self.stopWaiting(token) }
                }
            }
            if let problem { throw problem }
            return note
        }

        private func stopWaiting(_ token: UUID) {
            watchers[token] = nil
            waiters.removeValue(forKey: token)?.resume(throwing: CancellationError())
        }
    }

    @MainActor private static var jobs: [String: Job] = [:]
    /// True while a load runs: only one model loads at a time, whichever model it is.
    @MainActor private static var loading = false

    /// Gets `model` ready in LM Studio and returns what that took, for History (nil when it was
    /// ready already). `onLine` gets each line to show ("Starting LM Studio…", "Loading Sample
    /// Vision 24B (18 GB)…") and nil at the end. Throws a `Problem` with the reason when it cannot.
    @MainActor @discardableResult
    static func ready(model: String, baseURL: String,
                      onLine: @escaping @MainActor (String?) -> Void = { _ in }) async throws -> String? {
        try Task.checkCancellation()
        guard validIdentifier(model) else { throw Problem.notFound(model) }
        let id = baseURL + "\n" + model
        let job: Job
        if let running = jobs[id] {
            job = running
        } else {
            job = Job()
            jobs[id] = job
            Task { @MainActor in
                var note: String?
                var problem: Problem?
                do {
                    note = try await prepare(model: model, baseURL: baseURL, job: job)
                } catch let reason as Problem {
                    problem = reason
                } catch {
                    problem = .failed(model, detail: error.localizedDescription)
                }
                if jobs[id] === job { jobs[id] = nil }
                job.finish(note: note, problem: problem)
            }
        }
        return try await job.wait(onLine: onLine)
    }

    static func validIdentifier(_ id: String) -> Bool {
        !id.isEmpty && !id.hasPrefix("-") && !id.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    /// An estimate of the model files alone. Count every loaded instance, including
    /// unrelated copies. LM Studio still checks actual memory at load time.
    static func capacity(for requested: Set<String>, models: [Model],
                         memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> (bytes: Double, fits: Bool)? {
        guard requested.isSubset(of: Set(models.map(\.key))) else { return nil }
        var needed = 0.0
        for model in models {
            let copies = max(requested.contains(model.key) ? 1 : 0, model.loaded.count)
            guard copies > 0 else { continue }
            guard model.bytes > 0 else { return nil }
            needed += Double(model.bytes) * Double(copies)
        }
        let budget = Double(memory) - max(6 * 1_073_741_824, Double(memory) * 0.2)
        return (needed, needed <= budget)
    }

    @MainActor
    private static func prepare(model: String, baseURL: String, job: Job) async throws -> String? {
        var did: [String] = []
        if !(await isUp(baseURL)) {
            guard tool != nil else { throw Problem.notInstalled }
            job.line = "Starting LM Studio"
            let began = Date()
            guard await startServer(baseURL: baseURL) else { throw Problem.didNotStart }
            did.append("started LM Studio in \(seconds(since: began))")
        }
        guard let list = try? await models(baseURL: baseURL) else {
            // An LM Studio whose list cannot be read: leave the model to LM Studio, as before.
            debugLog("LM Studio: its model list could not be read; \(model) is left to LM Studio")
            return did.isEmpty ? nil : did.joined(separator: "; ")
        }
        guard let entry = list.first(where: { $0.key == model }) else {
            // LM Studio hides helper models from its own list but still offers them for requests.
            let offered = (try? await ModelClient.listModels(provider: .local, baseURL: baseURL, key: nil, timeout: 3)) ?? []
            throw offered.contains(model) ? Problem.unsuitable(model) : Problem.notFound(model)
        }
        guard entry.canControl else { throw Problem.unsuitable(entry.name) }
        // Loaded already, with whatever settings it has: used as it is, never loaded again.
        if entry.isLoaded { return did.isEmpty ? nil : did.joined(separator: "; ") }

        // One load at a time: wait for another model's load to end, then look again.
        while loading && job.hasWaiters { try await Task.sleep(for: .milliseconds(100)) }
        guard job.hasWaiters else { throw CancellationError() }
        loading = true
        defer { loading = false }
        let now = try await models(baseURL: baseURL)
        guard job.hasWaiters else { throw CancellationError() }
        guard let current = now.first(where: { $0.key == model }) else { throw Problem.notFound(model) }
        if current.isLoaded { return did.isEmpty ? nil : did.joined(separator: "; ") }
        let residents = now.filter { $0.isLoaded && $0.kind == "llm" }
        // A solo model may use memory mapping or partial offload. Intervene only
        // if another model already occupies the space we would need.
        if !residents.isEmpty, capacity(for: [model], models: now)?.fits == false {
            throw Problem.noMemory(entry.name, inTheWay: residents)
        }
        guard let tool else { throw Problem.failed(entry.name, detail: "its lms tool wasn\u{2019}t found.") }
        let size = entry.sizeText
        job.line = "Loading \(entry.name)\(size.isEmpty ? "" : " (\(size))")"
        let began = Date()
        let outcome = await run(tool, ["load", model, "--yes",
                                       "--context-length", String(Tuning.lmStudioContextLength),
                                       "--parallel", String(Tuning.lmStudioParallel),
                                       "--ttl", String(Tuning.lmStudioIdleUnload)],
                                timeout: Tuning.lmStudioLoadTimeout)
        // Success only when LM Studio's list says it is loaded, whatever the tool printed.
        let after = (try? await models(baseURL: baseURL)) ?? []
        if after.first(where: { $0.key == model })?.isLoaded == true {
            did.append("loaded \(entry.name)\(size.isEmpty ? "" : " (\(size))") in \(seconds(since: began))")
            return did.joined(separator: "; ")
        }
        // Only other chat models take the room a model needs; a small embedding model another app
        // may rely on is never named or offered for unloading.
        let inTheWay = after.filter { $0.key != model && $0.isLoaded && $0.kind == "llm" }
        switch outcome {
        case .timedOut:
            throw Problem.timedOut(entry.name)
        case .couldNotRun:
            throw Problem.failed(entry.name, detail: "its lms tool didn\u{2019}t run.")
        case .finished(let status, let output):
            if status == 0 {
                throw Problem.failed(entry.name, detail: "LM Studio said it loaded, but it isn\u{2019}t loaded.")
            }
            throw problem(loading: entry.name, output: output, inTheWay: inTheWay)
        }
    }

    /// Starts LM Studio's server (and LM Studio itself, in the background, if it is closed).
    /// True once the server answers.
    static func startServer(baseURL: String) async -> Bool {
        guard ProviderKind.local.accepts(baseURL: baseURL) else { return false }
        if await isUp(baseURL) { return true }
        guard let tool else { return false }
        // Only on this Mac; never opened to the network or to web pages.
        var arguments = ["server", "start", "--bind", "127.0.0.1"]
        if let port = URL(string: baseURL)?.port { arguments += ["--port", String(port)] }
        _ = await run(tool, arguments, timeout: Tuning.lmStudioStartTimeout, capture: false)
        let deadline = Date().addingTimeInterval(Tuning.lmStudioAnswerWait)
        repeat {
            if await isUp(baseURL) { return true }
            try? await Task.sleep(for: .milliseconds(250))
        } while Date() < deadline
        return await isUp(baseURL)
    }

    /// The Start button in Settings: starts the server, showing the line while it does.
    @MainActor
    static func start(baseURL: String) async -> Bool {
        LMStudioActivity.shared.line = "Starting LM Studio"
        defer { LMStudioActivity.shared.line = nil }
        return await startServer(baseURL: baseURL)
    }

    /// Unloads another model, only ever after the owner clicked to. True once it is unloaded.
    @MainActor
    static func unload(_ other: Model, baseURL: String) async -> Bool {
        guard let tool, other.kind == "llm", other.isLoaded, other.loaded.allSatisfy(validIdentifier),
              !loading, jobs.isEmpty else { return false }
        loading = true
        defer { loading = false }
        guard let current = try? await models(baseURL: baseURL),
              current.first(where: { $0.key == other.key })?.loaded == other.loaded,
              !Task.isCancelled else { return false }
        LMStudioActivity.shared.line = "Unloading \(other.name)"
        defer { LMStudioActivity.shared.line = nil }
        for identifier in other.loaded {
            guard !Task.isCancelled else { return false }
            _ = await run(tool, ["unload", identifier], timeout: 60)
        }
        let after = try? await models(baseURL: baseURL)
        return after?.first(where: { $0.key == other.key })?.isLoaded == false
    }

    private static func seconds(since start: Date) -> String {
        String(format: "%.1f s", Date().timeIntervalSince(start))
    }

    // MARK: - Running the tool

    enum Outcome: Sendable {
        case finished(status: Int32, output: String)
        case timedOut
        case couldNotRun
    }

    /// Runs LM Studio's tool and returns how it ended, with what it printed (both streams, the
    /// last 32 KB). Output is read as it comes, so a long progress bar never fills the pipe.
    static func run(_ tool: URL, _ arguments: [String], timeout: Double, capture: Bool = true) async -> Outcome {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = tool
            process.arguments = arguments
            process.standardInput = FileHandle.nullDevice
            let tail = OutputTail()
            let pipe = capture ? Pipe() : nil
            if let pipe {
                process.standardOutput = pipe
                process.standardError = pipe
                pipe.fileHandleForReading.readabilityHandler = { handle in
                    let data = handle.availableData
                    if data.isEmpty { handle.readabilityHandler = nil } else { tail.append(data) }
                }
            } else {
                // A server it starts may outlive it: nothing of Wingsuit's is left open in it.
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
            }
            let once = Once()
            process.terminationHandler = { finished in
                // A moment for the last of the output to be read.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) {
                    pipe?.fileHandleForReading.readabilityHandler = nil
                    once.run { continuation.resume(returning: .finished(status: finished.terminationStatus, output: tail.text)) }
                }
            }
            do {
                try process.run()
            } catch {
                pipe?.fileHandleForReading.readabilityHandler = nil
                once.run { continuation.resume(returning: .couldNotRun) }
                return
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                guard process.isRunning else { return }
                process.terminate()
                once.run { continuation.resume(returning: .timedOut) }
            }
        }
    }
}

/// What LM Studio is doing for Wingsuit right now, for Settings to show whichever path started it.
@MainActor
@Observable
final class LMStudioActivity {
    static let shared = LMStudioActivity()
    /// "Starting LM Studio…", "Loading Sample Vision 24B (18 GB)…", or nil.
    var line: String?
}

/// The end of a process's output, collected from any thread.
final class OutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()

    func append(_ more: Data) {
        lock.lock()
        defer { lock.unlock() }
        data.append(more)
        if data.count > 32_768 { data = data.suffix(32_768) }
    }

    var text: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Runs a closure at most once, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !done else { return }
        done = true
        body()
    }
}
