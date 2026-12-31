import Foundation

/// A task snapshots one explicit pairing. Only the model choice is persisted.
/// Its credential is resolved separately from the planner's, even on a shared provider.
struct FastModel: Sendable {
    let planner: ModelChoice
    let choice: ModelChoice
    private let key: String?

    init?(planner: ModelChoice, choice: ModelChoice, keyFor: (ProviderKind) -> String? = KeyStore.key(for:)) {
        guard Self.accepts(choice, for: planner) else { return nil }
        self.planner = planner
        self.choice = choice
        if choice.provider.needsKey {
            guard let credential = keyFor(choice.provider), !credential.isEmpty else { return nil }
            key = credential
        } else {
            key = nil
        }
    }

    func client(tools: Set<String>) -> ModelClient {
        ModelClient(choice: choice, key: key, webSearch: false, allowedTools: tools)
    }

    /// Notes, appearance and event classification may include dictation or earlier
    /// turns. Keep those routes local even if cloud navigation is enabled.
    var localPair: Bool { planner.provider.onDevice && choice.provider.onDevice }
    var localHost: ModelChoice? { Self.host(for: choice, planner: planner) }

    /// Count Main against this server's inventory only when it actually runs there.
    static func host(for fast: ModelChoice, planner: ModelChoice) -> ModelChoice? {
        guard fast.provider.onDevice, fast.isConfigured, planner.isConfigured else { return nil }
        var host = fast
        host.model = planner.baseURL == fast.baseURL ? planner.model : ""
        return host
    }

    static func options(on server: LocalServer, for planner: ModelChoice) -> [String] {
        let candidate = ModelChoice(provider: .local, baseURL: server.baseURL, model: "", source: server.name)
        guard let host = host(for: candidate, planner: planner) else { return [] }
        return LocalDriver.smallOptions(for: host, in: [server]).map(\.id)
    }

    static func accepts(_ fast: ModelChoice, for planner: ModelChoice) -> Bool {
        planner.isConfigured && fast.isConfigured && LocalDriver.valid(fast.model) &&
            (fast.baseURL != planner.baseURL || fast.model != planner.model)
    }

    /// Old preferences were bare local IDs. They must never become cloud opt-ins.
    static func local(_ id: String, for planner: ModelChoice) -> ModelChoice? {
        guard var choice = LocalDriver.host(for: planner) else { return nil }
        choice.model = id
        return accepts(choice, for: planner) ? choice : nil
    }

    static func selected(for planner: ModelChoice, defaults: UserDefaults = .standard) -> ModelChoice? {
        let key = LocalDriver.preference(for: planner)
        if let id = defaults.object(forKey: key) as? String { return local(id, for: planner) }
        guard let data = defaults.data(forKey: key),
              let choice = try? JSONDecoder().decode(ModelChoice.self, from: data),
              accepts(choice, for: planner) else { return nil }
        return choice
    }

    @discardableResult
    static func save(_ choice: ModelChoice?, for planner: ModelChoice, defaults: UserDefaults = .standard) -> Bool {
        guard planner.isConfigured else { return false }
        let key = LocalDriver.preference(for: planner)
        guard let choice else {
            defaults.removeObject(forKey: key)
            return true
        }
        guard accepts(choice, for: planner), let data = try? JSONEncoder().encode(choice) else { return false }
        defaults.set(data, forKey: key)
        return true
    }

    func available() async -> Bool {
        guard let localHost else { return !Task.isCancelled }
        return await LocalDriver.available(for: localHost, selection: choice.model) == choice.model
    }
}
