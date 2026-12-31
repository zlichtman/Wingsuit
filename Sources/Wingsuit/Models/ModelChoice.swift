import Foundation

/// Who answers. The owner attaches one on first launch and changes it later by asking.
enum ProviderKind: String, Codable, CaseIterable, Sendable {
    /// A model server on this Mac, such as LM Studio or Ollama. Wingsuit connects to the loopback interface.
    case local
    case anthropic
    case openai
    case gemini
    case meta

    var name: String {
        switch self {
        case .local: "Local server"
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .gemini: "Gemini"
        case .meta: "Muse"
        }
    }

    /// Where requests go. Local servers have their own address, found at run time.
    var baseURL: String {
        switch self {
        case .local: ""
        case .anthropic: "https://api.anthropic.com/v1"
        case .openai: "https://api.openai.com/v1"
        case .gemini: "https://generativelanguage.googleapis.com/v1beta/openai"
        case .meta: "https://api.meta.ai/v1"
        }
    }

    /// Whether every picture of a task stays in what the provider is sent. Its cache covers the
    /// older ones, and its earlier reasoning stays valid only while nothing before it changes.
    var keepsPictures: Bool { self == .anthropic || self == .openai }

    /// A cloud key belongs to exactly one API. Local servers may run on different ports,
    /// but their address must be a literal loopback address in the format we use for discovery.
    func accepts(baseURL candidate: String) -> Bool {
        guard self == .local else { return candidate == baseURL }
        guard let port = URLComponents(string: candidate)?.port, (1...65535).contains(port) else { return false }
        return candidate == "http://127.0.0.1:\(port)/v1"
    }

    /// The first recipient. A server can be configured to forward requests.
    var host: String {
        switch self {
        case .local: "this Mac"
        case .anthropic: "api.anthropic.com"
        case .openai: "api.openai.com"
        case .gemini: "generativelanguage.googleapis.com"
        case .meta: "api.meta.ai"
        }
    }

    var onDevice: Bool { self == .local }
    var needsKey: Bool { !onDevice }

    /// Both pickers name the recipient before the user applies the selection.
    func sharingNotice(source: String) -> String {
        if onDevice {
            return "\(source) on this Mac receives your requests and any shared screen content. A local server can forward data off this Mac. Check its settings."
        }
        return "\(name) receives your requests and any shared screen content."
    }
}

/// The attached model, remembered between launches. The key is not part of it: keys stay in
/// the Keychain.
struct ModelChoice: Codable, Hashable, Sendable {
    var provider: ProviderKind
    var baseURL: String
    var model: String
    /// What to call the source in the interface: "Anthropic", "LM Studio".
    var source: String

    private static let defaultsKey = "attachedModel"

    /// Preferences are editable outside the app. Restore only a destination the picker offers,
    /// before looking up a key or warming a connection.
    var isConfigured: Bool {
        guard provider.accepts(baseURL: baseURL) else { return false }
        if provider.onDevice {
            if usesOllama && LocalServer.cloudTag(model) { return false }
            return LocalServer.known.contains { $0.baseURL == baseURL && $0.name == source }
        }
        return source == provider.name || (provider == .meta && source == "Meta Muse") ||
            (provider == .gemini && source == "Google Gemini")
    }

    private var usesOllama: Bool {
        provider == .local && (source == "Ollama" || baseURL == LocalServer.ollamaURL)
    }

    /// Check each request, including saved choices. A local alias can be repointed between
    /// discovery and use. Only the model identifier goes to the server during this check.
    func verifyLocalDestination() async throws {
        try Task.checkCancellation()
        guard usesOllama else { return }
        guard !LocalServer.cloudTag(model) else { throw LocalModelProblem.remote }
        let info = await LocalServer.details(model, baseURL: baseURL)
        try Task.checkCancellation()
        guard let info else { throw LocalModelProblem.unverified }
        guard !info.remote else { throw LocalModelProblem.remote }
        if let capabilities = info.capabilities {
            ModelVision.record([(model, capabilities.contains("vision"))], baseURL: baseURL)
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> ModelChoice? {
        guard let data = defaults.data(forKey: defaultsKey),
              var choice = try? JSONDecoder().decode(ModelChoice.self, from: data),
              choice.isConfigured else { return nil }
        if !choice.provider.onDevice { choice.source = choice.provider.name }
        return choice
    }

    func save(to defaults: UserDefaults = .standard) {
        if isConfigured, let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    static func forget() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }
}

enum LocalModelProblem: LocalizedError {
    case remote, unverified, textOnly

    var errorDescription: String? {
        switch self {
        case .remote: "Ollama reports a cloud model. Choose a model downloaded to this Mac."
        case .unverified: "Wingsuit couldn’t check this Ollama model. Check the server and try again."
        case .textOnly: "This model can only read text."
        }
    }
}

/// A model server found on this Mac.
struct LocalServer: Equatable, Sendable {
    var name: String
    var baseURL: String
    /// Models that can use tools, including text-only models, the best default first.
    var models: [String]
    /// False when LM Studio is installed but not running: its row offers to start it.
    var running = true
    /// What LM Studio says about each model (its name, size, whether it is loaded), by id.
    var info: [String: LMStudio.Model] = [:]

    /// The servers people run, at their usual addresses. Each is asked what it has.
    static let ollamaURL = "http://127.0.0.1:11434/v1"
    static let known: [(name: String, baseURL: String)] = [
        ("LM Studio", "http://127.0.0.1:1234/v1"),
        ("Ollama", ollamaURL),
    ]

    /// Looks for the servers, at their usual addresses or the ones given (self-tests). Never starts
    /// anything: an LM Studio that is installed but closed is listed as not running.
    static func discover(_ servers: [(name: String, baseURL: String)] = known) async -> [LocalServer] {
        await withTaskGroup(of: LocalServer?.self) { group in
            for server in servers {
                group.addTask {
                    server.name == "LM Studio"
                        ? await lmStudio(baseURL: server.baseURL)
                        : await other(name: server.name, baseURL: server.baseURL)
                }
            }
            var found: [LocalServer] = []
            for await server in group {
                if let server { found.append(server) }
            }
            return found.sorted { $0.name < $1.name }
        }
    }

    /// LM Studio, from its own list: only chat models that use tools, so helper
    /// models such as a speculative-decoding draft and embedding models are left out.
    private static func lmStudio(baseURL: String) async -> LocalServer? {
        guard await LMStudio.isUp(baseURL) else {
            return LMStudio.tool == nil ? nil : LocalServer(name: "LM Studio", baseURL: baseURL, models: [], running: false)
        }
        if let list = try? await LMStudio.models(baseURL: baseURL, timeout: 1.5) {
            let usable = LMStudio.usable(list)
            return LocalServer(name: "LM Studio", baseURL: baseURL, models: usable.map(\.key),
                               info: Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first }))
        }
        return await other(name: "LM Studio", baseURL: baseURL)
    }

    /// Ollama lists remote aliases alongside downloaded models. Check their metadata
    /// before offering them, preserving the server's original order.
    private static func other(name: String, baseURL: String) async -> LocalServer? {
        guard let ids = try? await ModelClient.listModels(provider: .local, baseURL: baseURL, key: nil, timeout: 1.5) else {
            return nil
        }
        guard name == "Ollama" else { return LocalServer(name: name, baseURL: baseURL, models: ids) }
        let models = await withTaskGroup(of: (Int, Details?).self) { group in
            for (index, id) in ids.enumerated() where !cloudTag(id) {
                group.addTask { (index, await details(id, baseURL: baseURL)) }
            }
            var found = [Int: Details]()
            for await (index, info) in group {
                if let info, !info.remote { found[index] = info }
            }
            return found
        }
        ModelVision.record(models.compactMap { index, info in
            info.capabilities.map { (ids[index], $0.contains("vision")) }
        }, baseURL: baseURL)
        let offered = ids.indices.compactMap { index -> String? in
            guard let info = models[index], info.capabilities?.contains("tools") != false else { return nil }
            return ids[index]
        }
        return LocalServer(name: name, baseURL: baseURL, models: offered)
    }

    static func cloudTag(_ id: String) -> Bool {
        let name = id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().split(separator: "/").last ?? ""
        let parts = name.split(separator: ":", maxSplits: 1)
        return parts.first?.hasSuffix("-cloud") == true ||
            (parts.count == 2 && parts[1].split(separator: "-").contains("cloud"))
    }

    struct Details: Sendable {
        let remote: Bool
        let capabilities: [String]?

        init?(_ data: Data) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  object["error"] == nil else { return nil }
            remote = ["remote_host", "remote_model"].contains { key in
                guard let value = object[key] else { return false }
                return (value as? String) != ""
            }
            capabilities = object["capabilities"] as? [String]
            guard remote || capabilities != nil || object["details"] is [String: Any] else { return nil }
        }
    }

    static func details(_ id: String, baseURL: String) async -> Details? {
        guard ProviderKind.local.accepts(baseURL: baseURL),
              let url = URL(string: LMStudio.root(of: baseURL) + "/api/show") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 1.5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["model": id])
        guard let (data, response) = try? await ModelClient.send(request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return Details(data)
    }
}

/// Which local models cannot see pictures, as their server says. They still work the Mac, from
/// the numbered list of on-screen controls Wingsuit sends with every step, with no screenshots.
enum ModelVision {
    private static let lock = NSLock()
    private static func key(_ baseURL: String) -> String { "modelsWithoutVision.\(baseURL)" }

    static func record(_ models: [(key: String, vision: Bool)], baseURL: String, defaults: UserDefaults = .standard) {
        guard !models.isEmpty else { return }
        lock.withLock {
            let previous = Set(defaults.stringArray(forKey: key(baseURL)) ?? [])
            var blind = previous
            for model in models {
                if model.vision { blind.remove(model.key) } else { blind.insert(model.key) }
            }
            if blind != previous { defaults.set(blind.sorted(), forKey: key(baseURL)) }
        }
    }

    /// Whether this model is known not to see pictures. Unknown models are sent pictures.
    static func isBlind(_ choice: ModelChoice, defaults: UserDefaults = .standard) -> Bool {
        choice.provider.onDevice && (defaults.stringArray(forKey: key(choice.baseURL)) ?? []).contains(choice.model)
    }
}
