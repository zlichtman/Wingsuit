import AppKit
import SwiftUI
import WingsuitKernel

/// The steps of attaching a model: choose where it comes from, give a key if it needs one, then
/// pick the model from what that account or server really offers.
@MainActor
@Observable
final class AttachModel {
    enum Step: Equatable {
        case choose
        case key(ProviderKind)
        case pick(ProviderKind, baseURL: String, source: String)
    }

    var step: Step = .choose
    var servers: [LocalServer] = []
    var lookingForLocal = false
    var key = ""
    var models: [String] = []
    /// What LM Studio says about the models being picked from (name, size, loaded), by id.
    var info: [String: LMStudio.Model] = [:]
    var selected = ""
    var busy = false
    var problem: String?
    /// What the model test is doing ("Loading", "Testing a sample click and label"), or nil.
    var line: String?
    /// How the latest model test went. A failed test never undoes the choice.
    var tested: TestResult?
    /// The model being tested now, or nil.
    var testingModel: ModelChoice?
    var onAttached: ((ModelChoice) -> Void)?
    /// The test that runs by itself after a model on this Mac is picked did not pass: the model
    /// tested, and why.
    var onTestFailed: ((ModelChoice, String) -> Void)?

    struct TestResult: Equatable {
        var choice: ModelChoice
        var passed: Bool
        var text: String
        /// LM Studio could not get the model ready, when that is why it failed.
        var problem: LMStudio.Problem?
    }

    @ObservationIgnored private var discovery: Task<Void, Never>?
    @ObservationIgnored private var connection: Task<Void, Never>?
    /// The model test. Leaving the picker does not stop it: its result belongs to the model in use.
    @ObservationIgnored private var testing: Task<Void, Never>?
    @ObservationIgnored private var pendingKey: String?
    var canApply: () -> Bool = { true }

    func cancel() {
        connection?.cancel()
        discovery?.cancel()
        pendingKey = nil
        busy = false
        lookingForLocal = false
        step = .choose
        key = ""
        models = []
        info = [:]
        selected = ""
        problem = nil
    }

    func begin() {
        cancel()
        findLocal()
    }

    func findLocal() {
        discovery?.cancel()
        lookingForLocal = true
        discovery = Task {
            let found = await LocalServer.discover()
            guard !Task.isCancelled else { return }
            servers = found
            lookingForLocal = false
        }
    }

    func choose(_ provider: ProviderKind) {
        cancel()
        if let saved = KeyStore.key(for: provider) {
            connect(provider, key: saved)
        } else {
            key = ""
            step = .key(provider)
        }
    }

    func choose(_ server: LocalServer) {
        cancel()
        guard server.running else { start(server); return }
        models = server.models
        info = server.info
        selected = server.models.first ?? ""
        step = .pick(.local, baseURL: server.baseURL, source: server.name)
    }

    /// Starts LM Studio's server (its row's Start), then looks again.
    func start(_ server: LocalServer) {
        busy = true
        problem = nil
        connection = Task {
            let started = await LMStudio.start(baseURL: server.baseURL)
            guard !Task.isCancelled else { return }
            busy = false
            if started { findLocal() } else { problem = LMStudio.Problem.didNotStart.line }
        }
    }

    /// Only save the checked key when the owner applies their model selection.
    func connect(_ provider: ProviderKind, key: String) {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !busy else { return }
        busy = true
        pendingKey = nil
        problem = nil
        connection = Task {
            do {
                let found = try await ModelClient.listModels(provider: provider, baseURL: provider.baseURL, key: trimmed)
                if found.isEmpty, provider == .meta {
                    throw ModelError.declined("This key has no standard Muse models with vision and tools.")
                }
                guard !found.isEmpty else { throw ModelError.unreadable }
                guard !Task.isCancelled else { return }
                pendingKey = trimmed
                self.key = ""
                models = found
                selected = found[0]
                step = .pick(provider, baseURL: provider.baseURL, source: provider.name)
            } catch {
                guard !Task.isCancelled else { return }
                let selection = ModelChoice(provider: provider, baseURL: provider.baseURL, model: "", source: provider.name)
                problem = Conversation.line(for: error, choice: selection)
                self.key = ""
                step = .key(provider)
            }
            busy = false
        }
    }

    /// Save a validated provider connection without assigning either role.
    func saveKey() -> Bool {
        guard !busy, canApply(), case .pick(let provider, let url, let source) = step,
              provider.needsKey, url == provider.baseURL, source == provider.name else { return false }
        if let pendingKey {
            guard KeyStore.set(pendingKey, for: provider) else {
                problem = "Couldn’t save the API key to Keychain. Unlock your keychain and try again."
                return false
            }
        } else if KeyStore.key(for: provider)?.isEmpty != false {
            problem = "Enter your API key to continue."
            return false
        }
        pendingKey = nil
        problem = nil
        return true
    }

    /// Only a local Main starts a test automatically. Fast has a separate selection
    /// and benchmark. Selecting it must not reset the conversation or start a paid call.
    func finish(fastFor planner: ModelChoice? = nil, defaults: UserDefaults = .standard) {
        guard !busy, case .pick(let provider, let baseURL, let source) = step, !selected.isEmpty else { return }
        guard canApply(), models.contains(selected) else {
            problem = "Wait for the current task to finish before switching models."
            return
        }
        let choice = ModelChoice(provider: provider, baseURL: baseURL, model: selected, source: source)
        guard choice.isConfigured else {
            problem = "Choose a server from the list again."
            return
        }
        if let planner {
            guard FastModel.accepts(choice, for: planner) else {
                problem = "Choose a different model for Fast."
                return
            }
            if provider.onDevice, !servers.contains(where: { server in
                server.baseURL == choice.baseURL && FastModel.options(on: server, for: planner).contains(choice.model)
            }) {
                problem = "Refresh local models and choose an available Fast model."
                return
            }
        }
        guard !provider.needsKey || saveKey() else { return }
        problem = nil
        if let planner {
            if !FastModel.save(choice, for: planner, defaults: defaults) { problem = "Couldn’t save the Fast model." }
            return
        }
        choice.save(to: defaults)
        onAttached?(choice)
        if provider.onDevice {
            test(choice, automatic: true)
        } else {
            testing?.cancel()
            testingModel = nil
            line = nil
            tested = nil
        }
    }

    /// Tests a model with a sample picture (`ModelCheck`), getting a model in LM Studio ready
    /// first. The result is shown beside the model; the choice stays whatever it is.
    func test(_ choice: ModelChoice, automatic: Bool = false) {
        testing?.cancel()
        tested = nil
        testingModel = choice
        let key = choice.provider.needsKey ? KeyStore.key(for: choice.provider) : nil
        testing = Task { [weak self] in
            let result: TestResult
            do {
                try await ModelCheck.run(choice: choice, key: key, onLine: { line in self?.line = line })
                result = TestResult(choice: choice, passed: true, text: "Sample click and label passed.")
            } catch is CancellationError {
                return
            } catch let problem as LMStudio.Problem {
                result = TestResult(choice: choice, passed: false, text: problem.line, problem: problem)
            } catch {
                result = TestResult(choice: choice, passed: false, text: error.localizedDescription)
            }
            guard let self, !Task.isCancelled else { return }
            self.tested = result
            self.testingModel = nil
            if automatic, !result.passed { self.onTestFailed?(choice, result.text) }
        }
    }

    /// The owner clicked to unload the models that left no room for `choice`: unload them, then
    /// get it ready and test it again.
    func unload(_ others: [LMStudio.Model], for choice: ModelChoice) {
        testing?.cancel()
        tested = nil
        testingModel = choice
        testing = Task { [weak self] in
            for other in others {
                let unloaded = await LMStudio.unload(other, baseURL: choice.baseURL)
                guard let self, !Task.isCancelled else { return }
                guard !unloaded else { continue }
                self.testingModel = nil
                self.tested = TestResult(choice: choice, passed: false,
                                         text: "LM Studio didn\u{2019}t unload \(other.name). Unload it in LM Studio and try again.")
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.test(choice)
        }
    }
}

/// The first-launch step: attach a model. Its title sits in the pill between the wings.
struct AttachView: View {
    @Bindable var model: AttachModel
    var permissions: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.step {
            case .choose: chooser
            case .key(let provider): keyEntry(provider)
            case .pick(let provider, _, let source): picker(provider, source: source)
            }
            if let problem = model.problem {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(red: 1, green: 0.72, blue: 0.72))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(width: CapsuleView.width, alignment: .leading)
        .wingGlass(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .onAppear { model.begin() }
        .onDisappear { model.cancel() }
    }

    private var chooser: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Choose a model to get started").font(.system(size: 15, weight: .semibold))
            VStack(spacing: 0) {
                if model.servers.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "desktopcomputer").frame(width: 22)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Local servers").font(.system(size: 14, weight: .medium))
                            Text(model.lookingForLocal
                                 ? "Finding local models"
                                 : "Start LM Studio or Ollama.")
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.ink.opacity(0.75))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 6)
                        Button("Refresh") { model.findLocal() }
                            .buttonStyle(InkButtonStyle(prominent: false))
                            .disabled(model.lookingForLocal)
                    }
                    .padding(.vertical, 9)
                } else {
                    ForEach(model.servers, id: \.baseURL) { server in
                        row(title: server.name,
                            detail: !server.running
                                ? (LMStudioActivity.shared.line ?? "Start server")
                                : server.models.isEmpty
                                ? "No eligible models"
                                : "\(server.models.count) available") {
                            model.choose(server)
                        }
                        .disabled(server.running && server.models.isEmpty || model.busy)
                    }
                }
                ForEach(ProviderKind.allCases.filter(\.needsKey), id: \.self) { provider in
                    Divider()
                    row(title: provider.name, detail: "API key") {
                        model.choose(provider)
                    }
                }
            }
            if model.busy { ProgressView().controlSize(.small) }
            Divider()
            HStack {
                Label("Esc twice to stop", systemImage: "escape")
                    .font(.system(size: 12, weight: .medium))
                Spacer()
                Button("Permissions") { permissions?() }
                    .buttonStyle(InkButtonStyle(prominent: false))
                    .help("Enable Screen Recording and Computer Control")
            }
        }
    }

    private func row(title: String, detail: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ProviderMark(name: title)
                Text(title).font(.system(size: 14, weight: .medium))
                Spacer(minLength: 6)
                Text(detail).font(.system(size: 12)).foregroundStyle(Theme.ink.opacity(0.84))
                    .lineLimit(2).multilineTextAlignment(.trailing)
                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.ink.opacity(0.5))
            }
            .padding(.vertical, 9)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }

    private func keyEntry(_ provider: ProviderKind) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProviderMark(name: provider.name)
                Text("\(provider.name) API key").font(.system(size: 15, weight: .semibold))
            }
            SecureField("Paste your API key", text: $model.key)
                .textFieldStyle(.roundedBorder).privacySensitive()
                .onSubmit { model.connect(provider, key: model.key) }
            Text("Saved in Keychain. Sent only to \(provider.host).")
                .font(.system(size: 12))
                .foregroundStyle(Theme.ink.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Back") { model.begin() }
                    .buttonStyle(InkButtonStyle(prominent: false))
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
                Button("Connect") { model.connect(provider, key: model.key) }
                    .buttonStyle(InkButtonStyle())
                    .disabled(model.key.trimmingCharacters(in: .whitespaces).isEmpty || model.busy)
            }
        }
    }

    private func picker(_ provider: ProviderKind, source: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ProviderMark(name: source)
                Text(source).font(.system(size: 15, weight: .semibold))
            }
            Picker("Model", selection: $model.selected) {
                ForEach(model.models, id: \.self) { Text(model.info[$0]?.name ?? $0).tag($0) }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .disabled(model.busy)
            Text(provider.sharingNotice(source: source))
                .font(.system(size: 12))
                .foregroundStyle(Theme.ink.opacity(0.75))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Back") { model.begin() }
                    .buttonStyle(InkButtonStyle(prominent: false))
                Spacer()
                Button("Use") { model.finish() }
                    .buttonStyle(InkButtonStyle())
                    .disabled(model.selected.isEmpty || model.busy)
            }
        }
    }
}
