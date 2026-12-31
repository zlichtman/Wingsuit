import SwiftUI

/// One chooser for both roles. Browsing or testing never applies a new pairing.
struct SettingsModels: View {
    let model: SettingsModel
    let attach: AttachModel

    @State private var role = ActiveModelRole.main
    @State private var expanded = true
    @State private var query = ""
    @State private var enteredKey = false
    @State private var connecting: ProviderKind?
    @State private var testingFast: ModelChoice?
    @State private var fastResult: AttachModel.TestResult?
    @State private var unloading: LMStudio.Model?
    @State private var memoryError: String?
    @State private var showLoaded = false

    private var current: ModelChoice? { role == .main ? model.choice : model.fastChoice }
    private var memoryBusy: Bool {
        model.busyWithTask || testingFast != nil || attach.testingModel != nil || attach.busy ||
            LMStudioActivity.shared.line != nil || unloading != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            roles
            switch attach.step {
            case .choose: if expanded { providers }
            case .key(let provider): keyEntry(provider)
            case .pick(let provider, let url, let source): picker(provider, url: url, source: source)
            }
        }
        .onAppear { if !Theme.standIn { browse() } }
        .onDisappear { testingFast = nil; if !Theme.standIn { attach.cancel() } }
        .onChange(of: model.choice) { _, _ in
            testingFast = nil
            fastResult = nil
            role = .main
            browse()
        }
        .onChange(of: model.busyWithTask) { _, busy in
            if busy { testingFast = nil }
        }
        .task(id: testingFast) {
            guard let fast = testingFast, let main = model.choice, !Theme.standIn else { return }
            defer { if !Task.isCancelled { testingFast = nil } }
            guard let pair = FastModel(planner: main, choice: fast), await pair.available() else {
                guard !Task.isCancelled else { return }
                let reason = fast.provider.needsKey ? "Check your \(fast.source) API key." : "Check \(fast.source) and refresh."
                fastResult = .init(choice: fast, passed: false, text: reason)
                return
            }
            guard !Task.isCancelled, !model.busyWithTask else { return }
            let samples = await LocalDriver.benchmark(using: pair)
            guard !Task.isCancelled, model.choice == main, model.fastChoice == fast else { return }
            let times = samples.filter(\.correct).map(\.milliseconds).sorted()
            let passed = times.count == 5
            let result = passed ? "5 of 5 correct · \(times[2]) ms median" : "\(times.count) of 5 correct. Try a different tool model."
            fastResult = .init(choice: fast, passed: passed, text: result)
            if fast.provider.onDevice { attach.findLocal() }
        }
        .task(id: attach.step) {
            guard !Theme.standIn, case .choose = attach.step else { return }
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
                guard !memoryBusy, !attach.lookingForLocal,
                      let server = attach.servers.first(where: { $0.running && $0.name == "LM Studio" }),
                      let list = try? await LMStudio.models(baseURL: server.baseURL, timeout: 1),
                      !Task.isCancelled, !attach.lookingForLocal,
                      let index = attach.servers.firstIndex(of: server) else { continue }
                let info = Dictionary(list.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
                if info != server.info {
                    attach.servers[index].info = info
                    attach.servers[index].models = LMStudio.usable(list).map(\.key)
                }
            }
        }
        .onChange(of: attach.step) { _, step in
            query = ""
            if case let .pick(provider, url, _) = step, let choice = current,
               choice.provider == provider, choice.baseURL == url, attach.models.contains(choice.model) {
                attach.selected = choice.model
            }
        }
    }

    private var roles: some View {
        VStack(alignment: .leading, spacing: 12) {
            row(.main, choice: model.choice)
            Divider()
            row(.fast, choice: model.fastChoice)
            if model.busyWithTask {
                Label("Finish or pause the task to switch models.", systemImage: "pause.circle").font(.callout)
            }
            if let usage = model.lastUsage.summary {
                DisclosureGroup("Last Task") {
                    Text(verbatim: usage).frame(maxWidth: .infinity, alignment: .leading)
                        .font(.callout).textSelection(.enabled)
                }
            }
        }
        .padding(16)
        .background(SettingsInk.card(scheme), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor.opacity(0.15)))
    }

    @Environment(\.colorScheme) private var scheme

    private func row(_ target: ActiveModelRole, choice: ModelChoice?) -> some View {
        let main = target == .main
        let blocked = !main && model.choice == nil
        let active = role == target && expanded
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                Button {
                    if active, case .choose = attach.step {
                        expanded = false
                    } else {
                        role = target
                        expanded = true
                        browse()
                    }
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Image(systemName: main ? "cpu" : "bolt.fill")
                                    .foregroundStyle(Color.accentColor)
                                    .frame(width: 15)
                                Text(target.rawValue).fontWeight(.semibold)
                            }
                            Text(main ? "Plans and replies" : "Navigation and checks")
                                .font(.caption).lineLimit(1).minimumScaleFactor(0.9)
                        }
                        .frame(width: 126, alignment: .leading)
                        HStack(spacing: 10) {
                            if let choice {
                                ProviderMark(name: choice.source, size: 29)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(verbatim: choice.model).fontWeight(.medium)
                                        .lineLimit(1).truncationMode(.middle)
                                    Text("\(choice.source) · \(choice.provider.onDevice ? "Local" : "Cloud")")
                                        .font(.caption).foregroundStyle(Color.accentColor)
                                }
                            } else {
                                Text(main ? "Choose a Model" : "Off").fontWeight(.medium)
                            }
                            Spacer(minLength: 2)
                            Image(systemName: active ? "chevron.up" : "chevron.down").font(.caption.weight(.semibold))
                                .foregroundStyle(Color.accentColor)
                        }
                        .padding(.horizontal, 12).frame(height: 50)
                        .background(Color.accentColor.opacity(active ? 0.1 : 0.04), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.accentColor.opacity(active ? 0.6 : 0.12)))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(choice?.model ?? (blocked ? "Choose Main first" : "Choose a model"))
                .accessibilityAddTraits(active ? .isSelected : [])
                .disabled(blocked || memoryBusy)
                ModelTestButton(role: target, choice: choice) {
                    guard !Theme.standIn, !memoryBusy, let choice,
                          choice == (main ? model.choice : model.fastChoice) else { return }
                    if main {
                        attach.test(choice)
                    } else {
                        fastResult = nil
                        testingFast = choice
                    }
                }
                .disabled(choice == nil || memoryBusy || (choice?.provider.onDevice == true && attach.lookingForLocal))
            }
            if let choice {
                if main {
                    readiness(choice)
                } else if testingFast != nil {
                    HStack { ProgressView().controlSize(.small); Text("Testing five examples") }.font(.callout)
                } else if let reason = fastHold(choice) {
                    Label(reason, systemImage: "info.circle").font(.callout)
                } else if let result = fastResult, result.choice == choice {
                    Label(result.text, systemImage: result.passed ? "checkmark.circle.fill" : "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(result.passed ? Color.accentColor : .orange)
                }
            }
        }
    }

    private func fastHold(_ fast: ModelChoice) -> String? {
        guard let main = model.choice, let host = FastModel.host(for: fast, planner: main),
              !attach.lookingForLocal else { return nil }
        guard let server = attach.servers.first(where: { $0.baseURL == host.baseURL && $0.running }),
              server.models.contains(fast.model) else { return "Fast is unavailable. Using Main until \(fast.source) is ready." }
        return LocalDriver.holdReason(host: host, driver: fast.model, models: Array(server.info.values))
    }

    private func options(_ server: LocalServer) -> LocalServer {
        guard role == .fast, let main = model.choice else { return server }
        var filtered = server
        filtered.models = FastModel.options(on: server, for: main)
        return filtered
    }

    private var providers: some View {
        SettingsCard("Models", icon: "square.grid.2x2", reload: {
            if !Theme.standIn { attach.findLocal() }
        }, reloading: attach.lookingForLocal || memoryBusy) {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                ForEach(LocalServer.known, id: \.baseURL) { name, url in
                    let server = attach.servers.first { $0.baseURL == url }.map(options)
                    let count = server?.models.count ?? 0
                    let status = server == nil ? "Offline" : server?.running == false ? "Start" :
                        count == 0 ? "No matches" : count == 1 ? "1 model" : "\(count) models"
                    providerTile(name, detail: "Local · " + status, loading: attach.lookingForLocal) {
                        if let server { attach.choose(server) }
                    }
                    .disabled(server == nil || (server?.running == true && count == 0) || attach.lookingForLocal)
                }
                ForEach(ProviderKind.allCases.filter(\.needsKey), id: \.self) { provider in
                    providerTile(provider.name, detail: "Cloud · API key", loading: attach.busy && connecting == provider) {
                        connecting = provider
                        attach.choose(provider)
                    }
                }
            }
            .disabled(memoryBusy)
            if attach.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(connecting.map { "Connecting to " + $0.name } ?? "Starting LM Studio")
                    Spacer()
                    Button("Cancel") { browse() }
                }
            }
            if role == .fast {
                HStack {
                    Text("Choose a small tool model. LM Studio models must be under 8 GB.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if model.fastChoice != nil {
                        Button("Turn Off Fast") {
                            guard let main = model.choice, !memoryBusy, !Theme.standIn,
                                  FastModel.save(nil, for: main) else { return }
                            model.fastChoice = nil
                            fastResult = nil
                        }.disabled(memoryBusy)
                    }
                }
            }
            problem
            if let server = attach.servers.first(where: { $0.running && $0.name == "LM Studio" }) {
                residents(server)
            }
        }
    }

    private func providerTile(_ name: String, detail: String, loading: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 9) {
                ProviderMark(name: name, size: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).fontWeight(.medium)
                    Text(detail).font(.caption)
                }
                .lineLimit(1).minimumScaleFactor(0.86)
                Spacer(minLength: 0)
                if loading { ProgressView().controlSize(.small) }
                else if current?.source == name {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                }
            }
            .padding(10)
            .background(Color.accentColor.opacity(current?.source == name ? 0.13 : 0.055), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func residents(_ server: LocalServer) -> some View {
        let loaded = server.info.values.filter { $0.isLoaded && $0.kind == "llm" }.sorted { $0.key < $1.key }
        if !loaded.isEmpty {
            DisclosureGroup("In memory · \(loaded.count)", isExpanded: $showLoaded) {
                ForEach(loaded, id: \.key) { entry in
                    HStack {
                        Text(verbatim: entry.residentLabel)
                            .lineLimit(1).truncationMode(.middle).help(entry.residentLabel)
                        Spacer()
                        Button("Unload", systemImage: "eject") {
                            guard !memoryBusy else { return }
                            memoryError = nil
                            unloading = entry
                        }
                        .help("Unload \(entry.name) from LM Studio")
                        .disabled(memoryBusy || attach.lookingForLocal)
                    }.padding(.top, 4)
                }
            }
            .font(.callout)
            .task(id: unloading) {
                guard let entry = unloading else { return }
                defer { unloading = nil }
                guard !model.busyWithTask, !Task.isCancelled else { return }
                let success = await LMStudio.unload(entry, baseURL: server.baseURL)
                guard !Task.isCancelled else { return }
                if !success { memoryError = "Couldn’t unload \(entry.name). Refresh and try again." }
                attach.findLocal()
            }
        }
        if let memoryError { Text(verbatim: memoryError).font(.callout) }
    }

    private func browse() {
        query = ""
        connecting = nil
        enteredKey = false
        attach.begin()
    }

    @ViewBuilder private var problem: some View {
        if !Theme.standIn, let problem = attach.problem {
            Label(problem, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func keyEntry(_ provider: ProviderKind) -> some View {
        @Bindable var draft = attach
        let canConnect = !Theme.standIn && !attach.busy &&
            !attach.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        func connect() {
            guard canConnect else { return }
            enteredKey = true
            attach.connect(provider, key: attach.key)
        }
        return SettingsCard("\(provider.name) API Key", icon: "key") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ProviderMark(name: provider.name)
                    SecureField("Paste your API key", text: Theme.standIn ? .constant("") : $draft.key)
                    .textFieldStyle(.roundedBorder)
                    .privacySensitive()
                    .disabled(attach.busy)
                        .onSubmit { connect() }
                }
                Text("Both roles share this provider’s key. Saved in Keychain and sent only to \(provider.host).")
                    .font(.callout).foregroundStyle(.secondary)
                problem
                HStack {
                    back
                    Spacer()
                    if attach.busy { ProgressView().controlSize(.small) }
                    Button("Connect", action: connect).buttonStyle(.borderedProminent).disabled(!canConnect)
                }
            }
        }
    }

    private var back: some View {
        Button("Providers", systemImage: "chevron.left") { browse() }
    }

    /// What is happening to the model in use, and how its test went, with the Test button.
    @ViewBuilder private func readiness(_ choice: ModelChoice) -> some View {
        let activity = testingFast == nil && LMStudio.serves(choice) ? LMStudioActivity.shared.line : nil
        if let line = attach.testingModel == choice ? attach.line ?? activity : activity {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(line).foregroundStyle(.secondary)
            }
            .font(.callout)
        } else if let result = attach.tested, result.choice == choice {
            if result.passed {
                Label(result.text, systemImage: "checkmark.circle.fill")
                    .font(.callout).foregroundStyle(.secondary)
            } else if let problem = result.problem {
                // LM Studio's reason, with the one thing to do about it: unload what is in the way
                // (only on this click), or choose another model below.
                HStack(alignment: .firstTextBaseline) {
                    Label(problem.line, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    if case .noMemory(_, let inTheWay) = problem, !inTheWay.isEmpty {
                        Button(inTheWay.count == 1 ? "Unload \(inTheWay[0].name)" : "Unload Them") {
                            attach.unload(inTheWay, for: choice)
                        }
                        .disabled(memoryBusy)
                    }
                }
            } else {
                Label(result.text,
                      systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func sharingNotice(_ provider: ProviderKind, url: String, source: String, id: String?) -> String {
        if role == .fast {
            if provider.onDevice {
                return "Fast uses text only. Local servers may forward data. With a local Main, Fast can also organize notes and follow-ups."
            }
            return "\(provider.name) receives requests, navigation targets and change details for Fast steps. No screenshots. API charges may apply."
        }
        var notice = provider.sharingNotice(source: source)
        if let id {
            let main = ModelChoice(provider: provider, baseURL: url, model: id, source: source)
            if let fast = FastModel.selected(for: main), fast.provider.needsKey {
                notice += " This reactivates Fast navigation through \(fast.source). API charges may apply."
            }
        }
        return notice
    }

    private func picker(_ provider: ProviderKind, url: String, source: String) -> some View {
        let filter = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>()
        let matches = attach.models.filter { id in
            let candidate = ModelChoice(provider: provider, baseURL: url, model: id, source: source)
            if role == .fast {
                guard let planner = model.choice, FastModel.accepts(candidate, for: planner) else { return false }
            }
            return !id.isEmpty && seen.insert(id).inserted &&
                (filter.isEmpty || id.localizedStandardContains(filter)
                    || attach.info[id]?.name.localizedStandardContains(filter) == true)
        }
        let inUseID = current.flatMap { $0.provider == provider && $0.baseURL == url ? $0.model : nil }
        let selection = Binding<String?>(
            get: { matches.contains(attach.selected) ? attach.selected : nil },
            set: { if let value = $0 { attach.selected = value } }
        )
        let canApply = !memoryBusy && selection.wrappedValue != nil && (role == .main || model.choice != nil)
        return SettingsCard("\(role.rawValue) · \(source)", icon: provider.needsKey ? "cloud" : "desktopcomputer") {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    ProviderMark(name: source)
                    SettingsSearch(prompt: "Filter models", text: $query)
                    Text("\(matches.count)").monospacedDigit().foregroundStyle(.secondary)
                        .accessibilityLabel("\(matches.count) models")
                }

                if matches.isEmpty {
                    Text(role == .fast && filter.isEmpty ? "No other eligible models for Fast." : "No matching models").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 48)
                } else {
                    List(matches, id: \.self, selection: selection) { id in
                        HStack {
                            Text(verbatim: attach.info[id]?.name ?? id).lineLimit(1).truncationMode(.middle).help(id)
                            Spacer(minLength: 4)
                            if let info = attach.info[id] {
                                Text([info.sizeText, info.isLoaded ? "Loaded" : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if id == inUseID { Text("In use").font(.caption) }
                        }
                        .frame(minHeight: 24)
                        .contentShape(.rect)
                    }
                    .listStyle(.inset)
                    .frame(height: CGFloat(min(6, matches.count)) * 34 + 12)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .accessibilityLabel("Available models").disabled(attach.busy)
                }
                Text(sharingNotice(provider, url: url, source: source, id: selection.wrappedValue))
                    .font(.callout).foregroundStyle(.secondary)
                problem
                HStack {
                    back
                    if provider.needsKey {
                        Button("Change Key") {
                            attach.cancel()
                            enteredKey = false
                            attach.step = .key(provider)
                        }
                    }
                    Spacer()
                    if enteredKey && provider.needsKey {
                        Button("Save Key") {
                            guard !Theme.standIn, !memoryBusy, attach.saveKey() else { return }
                            fastResult = nil
                            browse()
                        }
                        .disabled(memoryBusy)
                        .help("Save this provider’s key without changing your models.")
                    }
                    let inUse = inUseID == attach.selected && !enteredKey
                    Button(inUse ? "In Use" : "Use as \(role.rawValue)") {
                        guard canApply, !memoryBusy, !Theme.standIn else { return }
                        if role == .fast {
                            guard let main = model.choice else { return }
                            attach.finish(fastFor: main)
                            guard attach.problem == nil else { return }
                            model.fastChoice = FastModel.selected(for: main)
                            fastResult = nil
                        } else {
                            attach.finish()
                            guard attach.problem == nil else { return }
                        }
                        browse()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!canApply || inUse)
                }
            }
        }
    }
}

/// Always occupy the same place in both rows. Paid examples require an
/// explicit confirmation scoped to the selected role and destination.
private struct ModelTestButton: View {
    let role: ActiveModelRole
    let choice: ModelChoice?
    let test: () -> Void
    @State private var confirming = false

    var body: some View {
        Button("Test", systemImage: "play.fill") {
            if choice?.provider.needsKey == true { confirming = true }
            else { test() }
        }
        .accessibilityLabel("Test \(role.rawValue)")
        .help(role == .main ? "Check a sample click and label." : "Check five sample navigation requests.")
        .onChange(of: choice) { confirming = false }
        .confirmationDialog("Test \(role.rawValue) with \(choice?.source ?? "")?", isPresented: $confirming,
                            titleVisibility: .visible) {
            Button("Test", action: test)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(role == .main ? "Two requests with a sample image. API charges may apply." :
                "Five text examples without your screen or chats. API charges may apply.")
        }
    }
}
