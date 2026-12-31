import Foundation

extension LocalDriver {
    /// A cloud planner can opt into local navigation. Construct a new, keyless local
    /// destination from the built-in allowlist. Never copy a cloud URL or key.
    static func host(for planner: ModelChoice) -> ModelChoice? {
        guard planner.isConfigured else { return nil }
        if planner.provider.onDevice { return planner }
        guard let server = LocalServer.known.first(where: { $0.name == "LM Studio" }) else { return nil }
        return ModelChoice(provider: .local, baseURL: server.baseURL, model: "", source: server.name)
    }

    static let sizeLimit: Int64 = 8_000_000_000

    static func smallOptions(for host: ModelChoice, in servers: [LocalServer]) -> [Option] {
        options(for: host, in: servers).filter {
            if let bytes = $0.bytes { return bytes < sizeLimit }
            return !LMStudio.serves(host)
        }
    }

    /// File sizes provide a lower bound only. Count every loaded copy once, including
    /// unrelated models. Leave room for macOS, apps, contexts and screen processing.
    static func holdReason(host: ModelChoice, driver: String, models: [LMStudio.Model],
                           memory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> String? {
        guard LMStudio.serves(host) else { return nil }
        guard let fast = models.first(where: { $0.key == driver }), fast.canControl,
              fast.bytes > 0, fast.bytes < sizeLimit, driver != host.model else {
            return "Choose a tool model under 8 GB."
        }
        if !host.model.isEmpty && !models.contains(where: { $0.key == host.model && $0.bytes > 0 }) {
            return "Refresh LM Studio to check the main model’s size."
        }
        let pair = Set([host.model, driver].filter { !$0.isEmpty })
        guard let estimate = LMStudio.capacity(for: pair, models: models, memory: memory) else {
            return "A loaded model’s size is unknown. Using the main model alone."
        }
        guard !estimate.fits else { return nil }
        let total = String(format: "%.1f", estimate.bytes / 1e9)
        return "Driver paused. Models would use about \(total) GB before context. Unload unused models in LM Studio, then refresh."
    }

    static func available(for planner: ModelChoice, selection: String) async -> String {
        guard !selection.isEmpty, let host = host(for: planner) else { return "" }
        guard LMStudio.serves(host) else { return selection }
        guard let models = try? await LMStudio.models(baseURL: host.baseURL, timeout: 0.65),
              holdReason(host: host, driver: selection, models: models) == nil,
              let fast = models.first(where: { $0.key == selection }),
              !isDraft(fast.name) else { return "" }
        // Do not rely on JIT, which can evict a different model on a shared server.
        if !fast.isLoaded {
            do {
                try await LMStudio.ready(model: selection, baseURL: host.baseURL)
                try Task.checkCancellation()
            } catch { return "" }
            guard let fresh = try? await LMStudio.models(baseURL: host.baseURL),
                  fresh.contains(where: { $0.key == selection && $0.isLoaded }),
                  holdReason(host: host, driver: selection, models: fresh) == nil else { return "" }
        }
        return selection
    }

    struct Sample {
        let correct: Bool
        let milliseconds: Int
    }

    /// Uses the production streaming client and proposal validator. No desktop
    /// observation, personal history, preferences, or execution enters this test.
    @MainActor
    static func benchmark(using pair: FastModel) async -> [Sample] {
        let examples: [(String, [Executor.Mark])] = [
            ("Open Calendar", []),
            ("Click Today", [.init(role: "button", label: "Today", center: CGPoint(x: 602, y: 45))]),
            ("Open System Information", []),
            ("Click Library", [.init(role: "button", label: "Library", center: CGPoint(x: 271, y: 314))]),
            // The visible tab relationship grounds this label. A generic
            // button with the same name must fall back to the planner.
            ("Click Details", [.init(role: "button", label: "Details", center: CGPoint(x: 1113, y: 791), structure: .tab)])
        ]
        var result: [Sample] = []
        for (request, marks) in examples {
            guard !Task.isCancelled,
                  let driver = LocalDriver(using: pair, request: request,
                                           pointing: false, marks: marks) else { break }
            let start = ContinuousClock.now
            let stream = driver.client.step(system: driver.prompt, turns: driver.turns)
            let call = await driver.proposal(from: stream)
            let elapsed = start.duration(to: .now).components
            let ms = Int(elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000)
            result.append(Sample(correct: call != nil, milliseconds: ms))
        }
        return result
    }
}
