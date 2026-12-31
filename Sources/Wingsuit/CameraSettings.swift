import SwiftUI

/// Camera use in Settings → Permissions: off, ask each time, only the ticked models, or any model.
struct CameraRow: View {
    let model: SettingsModel
    @State private var choosing = false

    var body: some View {
        @Bindable var consent = model.cameraConsent
        SettingRow("Camera", summary) {
            HStack(spacing: 8) {
                if consent.status == .denied, consent.use != .off {
                    Button("Open Settings") { model.onAllowCamera?() }.help(PrivacyPane.camera.directions)
                }
                if consent.use == .chosen {
                    Button(consent.models.isEmpty ? "Choose" : "\(consent.models.count) Chosen") { choosing = true }
                        .accessibilityLabel("Choose models for the camera")
                        .popover(isPresented: $choosing, arrowEdge: .bottom) { CameraModels(consent: consent, current: model.choice) }
                }
                Picker("Camera", selection: $consent.use) {
                    Text("Off").tag(CameraUse.off)
                    Text("Ask Each Time").tag(CameraUse.ask)
                    Text("Chosen Models").tag(CameraUse.chosen)
                    Text("Any Model").tag(CameraUse.any)
                }
                .labelsHidden().pickerStyle(.menu).fixedSize()
            }
        }
        .onChange(of: consent.use) { _, use in
            if use == .chosen, consent.models.isEmpty { choosing = true }
            if use == .chosen || use == .any, consent.status == .notDetermined { model.onAllowCamera?() }
        }
    }

    private var summary: String {
        let consent = model.cameraConsent
        if consent.use != .off {
            if consent.status == .restricted { return "Camera access is restricted on this Mac." }
            if consent.status == .denied { return "Turn on Wingsuit in macOS Camera settings." }
        }
        return switch consent.use {
        case .off: "Wingsuit can’t use the camera."
        case .ask: "Asks before a model sees a photo."
        case .chosen: "Models you choose get one photo per request. Others ask first."
        case .any: "Any model you use gets one photo per request without asking."
        }
    }
}

/// Every model the owner has set up, by where it comes from, each with a tick.
struct CameraModels: View {
    let consent: CameraConsent
    let current: ModelChoice?
    @State private var found: [ModelChoice] = []
    @State private var unreachable: [String] = []
    @State private var loading = true

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Models that may use the camera").font(.headline)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(sources, id: \.self) { source in
                        Text(source).font(.callout).foregroundStyle(.secondary).padding(.top, 6)
                        ForEach(listed.filter { $0.source == source }, id: \.self) { choice in
                            Toggle(choice.model, isOn: Binding(
                                get: { consent.models.contains(choice) },
                                set: { consent.set(choice, allowed: $0) }))
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 260)
            if loading {
                ProgressView().controlSize(.small)
            } else if !unreachable.isEmpty {
                Text("Couldn’t list models from \(unreachable.formatted()).").font(.callout).foregroundStyle(.secondary)
            } else if listed.isEmpty {
                Text("Add a model in Settings → Models first.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(16).frame(width: 340)
        .task { if !Theme.standIn { await load() } }
    }

    /// The ticked models and the one in use stay listed when their source can't be reached.
    private var listed: [ModelChoice] {
        var all: [ModelChoice] = []
        for choice in [current].compactMap({ $0 }) + consent.models + found
        where !all.contains(choice) && (!ModelVision.isBlind(choice) || consent.models.contains(choice)) { all.append(choice) }
        return all
    }

    private var sources: [String] {
        listed.reduce(into: []) { if !$0.contains($1.source) { $0.append($1.source) } }
    }

    private func load() async {
        for server in await LocalServer.discover() {
            found += server.models.map { ModelChoice(provider: .local, baseURL: server.baseURL, model: $0, source: server.name) }
        }
        for provider in ProviderKind.allCases where provider.needsKey {
            guard !Task.isCancelled else { return }
            guard let key = KeyStore.key(for: provider), !key.isEmpty else { continue }
            do {
                found += try await ModelClient.listModels(provider: provider, baseURL: provider.baseURL, key: key)
                    .map { ModelChoice(provider: provider, baseURL: provider.baseURL, model: $0, source: provider.name) }
            } catch { unreachable.append(provider.name) }
        }
        loading = false
    }
}
