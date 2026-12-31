import SwiftUI

@MainActor
protocol ReplyPack: AnyObject {
    static var size: String { get }
    var installed: Bool { get }
    var downloading: Bool { get }
    var canRemove: Bool { get }
    var progress: Double? { get }
    var problem: String? { get }
    func download()
    func cancelDownload()
}

extension PocketReplySpeech: ReplyPack {}
extension KokoroPack: ReplyPack {}
extension Supertonic3ReplySpeech: ReplyPack {}

struct SpokenReplyCard: View {
    let speaker: SpokenReplies
    var busy = false
    @State private var service: ReplyProvider?
    @State private var editing = false

    private var available: Bool {
        switch speaker.provider {
        case .kokoro: speaker.kokoro.installed && !speaker.removingKokoro
        case .pocket: speaker.pocket.installed
        case .supertonic: speaker.supertonic.installed
        default: true
        }
    }

    var body: some View {
        @Bindable var controls = speaker
        SettingsCard("Spoken Replies", icon: "speaker.wave.2") {
            SettingRow("Read Replies Aloud") {
                Toggle("Read Replies Aloud", isOn: $controls.enabled).labelsHidden().toggleStyle(.switch)
                    .disabled(!available && !speaker.enabled)
            }
            HStack(spacing: 12) {
                Text("Speed").fontWeight(.medium)
                Slider(value: Binding(get: { speaker.rate }, set: { speaker.rate = ReplySpeed.normalized($0) }),
                       in: ReplySpeed.range, step: 0.1) { Text("Speed") }
                    .labelsHidden().accessibilityValue(rateTitle)
                Text(rateTitle).monospacedDigit().frame(width: 40)
                Button(speaker.speaking ? "Stop" : "Preview", systemImage: speaker.speaking ? "stop.fill" : "play.fill") {
                    if speaker.speaking { speaker.stop() } else { speaker.preview() }
                }
                .disabled(!speaker.speaking && (busy || !available || editing))
                .help(speaker.provider.usesService ? "Send a sample sentence to \(speaker.provider.title)."
                      : "Preview on this Mac. Listening pauses during playback.")
            }
            if let problem = speaker.problem {
                Label(problem, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if speaker.provider.usesService { service = speaker.provider }
        }

        SettingsCard("On This Mac", icon: "desktopcomputer") {
            localRow(.kokoro, pack: speaker.kokoro, selection: $controls.voice,
                     options: ReplyVoice.allCases.map { ($0, $0.title) })
            Divider()
            localRow(.pocket, pack: speaker.pocket, selection: $controls.pocketVoice,
                     options: PocketVoice.allCases.map { ($0, $0.title) })
            if speaker.pocket.installed {
                Text("Pocket TTS by Kyutai · Core ML by Fluid Inference · Alba MacKenna [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/)")
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            localRow(.supertonic, pack: speaker.supertonic, selection: $controls.supertonicVoice,
                     options: SupertonicVoice.allCases.map { ($0, $0.title) })
        }

        SettingsCard("Voice Services", icon: "cloud") {
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow { serviceButton(.muse); serviceButton(.openAI) }
                GridRow { serviceButton(.elevenLabs); serviceButton(.custom) }
            }
            if let service {
                VoiceSetup(speaker: speaker, editing: $editing, profile: speaker.profile(service))
                    .id(service)
                    .disabled(busy)
            }
        }
    }

    private var rateTitle: String { String(format: "%.1f×", speaker.rate) }

    private func use(_ provider: ReplyProvider) {
        service = nil
        editing = false
        if speaker.provider != provider { speaker.provider = provider }
    }

    @ViewBuilder private func localRow<T: Hashable>(_ provider: ReplyProvider, pack: any ReplyPack,
                                                    selection: Binding<T>, options: [(T, String)]) -> some View {
        let ready = pack.installed
        let selected = ready && provider == speaker.provider
        HStack(spacing: 10) {
            let label = HStack(spacing: 8) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15)).foregroundStyle(selected ? Color.accentColor : .secondary)
                    .accessibilityHidden(true)
                SpeechMark(provider: provider)
                Text(provider.title).fontWeight(.medium).lineLimit(1)
            }.frame(width: 144, alignment: .leading).contentShape(Rectangle())
            if ready {
                Button { use(provider) } label: { label }
                    .buttonStyle(.plain).disabled(busy)
                    .accessibilityAddTraits(selected ? .isSelected : [])
            } else {
                label
            }
            if pack.downloading {
                if let progress = pack.progress { ProgressView(value: progress) }
                else { ProgressView().controlSize(.small); Spacer() }
            } else if !ready {
                Text(type(of: pack).size).font(.callout).monospacedDigit()
                if provider == .supertonic {
                    Link(destination: URL(string: "https://huggingface.co/Supertone/supertonic-3/blob/main/LICENSE")!) {
                        Text("License").font(.callout).foregroundStyle(Color.accentColor).underline()
                    }.buttonStyle(.plain).accessibilityLabel("Supertonic 3 OpenRAIL-M License")
                }
                Spacer(minLength: 0)
            } else {
                VoicePicker(provider: provider, selection: Binding(get: { selection.wrappedValue }, set: {
                    use(provider)
                    selection.wrappedValue = $0
                }), options: options)
                .disabled(busy)
            }
            PackAction(speaker: speaker, provider: provider, pack: pack, busy: busy)
        }.frame(minHeight: 29)
        if let error = pack.problem, error != speaker.problem {
            Label(error, systemImage: "exclamationmark.triangle").font(.callout)
        }
    }

    private func serviceButton(_ provider: ReplyProvider) -> some View {
        let selected = speaker.provider == provider
        let open = service == provider
        return Button {
            service = open ? nil : provider
            editing = !open && !selected
        } label: {
            HStack(spacing: 10) {
                SpeechMark(provider: provider)
                Text(provider.title).fontWeight(.medium)
                Spacer(minLength: 4)
                Image(systemName: selected ? "checkmark.circle.fill" : open ? "chevron.up" : "chevron.down")
                    .foregroundStyle(Color.accentColor).font(.system(size: selected ? 15 : 11, weight: .medium))
            }
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background(Color.accentColor.opacity(open ? 0.115 : 0.055), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityValue(open ? "Expanded" : "Collapsed")
    }
}

private struct PackAction: View {
    let speaker: SpokenReplies
    let provider: ReplyProvider
    let pack: any ReplyPack
    let busy: Bool
    @State private var confirm = false

    var body: some View {
        if pack.downloading {
            Button("Cancel") { pack.cancelDownload() }
                .accessibilityLabel("Cancel \(provider.title) Download")
        } else if pack.installed {
            Button("Remove", systemImage: "trash") { confirm = true }
                .accessibilityLabel("Remove \(provider.title)")
                .disabled(!pack.canRemove || busy || speaker.speaking || speaker.removingKokoro)
                .confirmationDialog("Remove \(provider.title) Voices?", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Move to Trash", role: .destructive) {
                        guard !busy else { return }
                        Task { await speaker.removeVoices(provider) }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text(speaker.provider == provider
                         ? "Wingsuit will use another installed voice or turn off spoken replies."
                         : "You can download these voices again at any time.")
                }
        } else {
            let action = speaker.previouslyRemoved(provider) ? "Restore" : "Download"
            Button(action, systemImage: "arrow.down.circle") { pack.download() }
                .accessibilityLabel("\(action) \(provider.title)")
                .help("\(action) \(type(of: pack).size) for offline speech.")
        }
    }
}

private struct VoicePicker<Value: Hashable>: View {
    let provider: ReplyProvider
    @Binding var selection: Value
    let options: [(Value, String)]

    var body: some View {
        Picker("\(provider.title) Voice", selection: $selection) {
            ForEach(options, id: \.0) { option in
                Text(verbatim: option.1).tag(option.0)
            }
        }
        .labelsHidden().pickerStyle(.menu).frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SpeechMark: View {
    let provider: ReplyProvider

    var body: some View {
        if provider == .muse {
            ProviderMark(name: "Muse")
        } else if provider == .openAI {
            ProviderMark(name: "OpenAI")
        } else {
            Image(systemName: symbol.0).font(.system(size: 14, weight: .semibold))
                .foregroundStyle(symbol.1).frame(width: 26, height: 26)
                .background(.white, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(.black.opacity(0.08)))
                .accessibilityHidden(true)
        }
    }

    private var symbol: (String, Color) {
        switch provider {
        case .kokoro: ("heart.fill", .pink)
        case .pocket: ("waveform", .indigo)
        case .supertonic: ("bolt.fill", .purple)
        case .elevenLabs: ("pause.fill", .black)
        case .custom: ("server.rack", .blue)
        case .openAI, .muse: ("waveform", .black)
        }
    }
}

private struct VoiceSetup: View {
    let speaker: SpokenReplies
    @Binding var editing: Bool
    @State private var draft: VoiceService
    @State private var key = ""
    @State private var status = ""
    @State private var customVoice: Bool

    init(speaker: SpokenReplies, editing: Binding<Bool>, profile: VoiceService) {
        self.speaker = speaker
        _editing = editing
        _draft = State(initialValue: profile)
        _customVoice = State(initialValue: profile.provider != .muse &&
                            (profile.provider == .custom || profile.voice != VoiceService(profile.provider).voice))
    }

    private var preset: String { VoiceService(draft.provider).voice }

    private var presetTitle: String {
        switch draft.provider {
        case .openAI: "Marin"
        default: "Default Voice"
        }
    }

    private var voiceChoice: Binding<String> {
        Binding(get: { customVoice ? "" : preset }, set: { value in
            customVoice = value.isEmpty
            draft.voice = value
        })
    }

    var body: some View {
        let custom = draft.provider == .custom
        let recipient = custom ? "The selected server" : draft.provider.title
        VStack(alignment: .leading, spacing: 10) {
            Text("\(recipient) receives reply or preview text only. Microphone audio and screenshots stay out of speech requests. AI voices may change words. Charges may apply.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if custom {
                TextField("Endpoint", text: $draft.endpoint, prompt: Text("https://host/v1/audio/speech"))
                    .onChange(of: draft.endpoint) { key = "" }
                    .help("OpenAI-compatible 24 kHz PCM over HTTPS or local loopback.")
                TextField("Model", text: $draft.model)
            } else {
                HStack {
                    Text("Voice")
                    if draft.provider == .muse {
                        VoicePicker(provider: .muse, selection: $draft.voice,
                                    options: MuseReplySpeech.voices.map { ($0, $0.capitalized) })
                    } else {
                        VoicePicker(provider: draft.provider, selection: voiceChoice,
                                    options: [(preset, presetTitle), ("", "Custom Voice ID")])
                            .help(preset)
                    }
                }
            }
            if customVoice { TextField("Voice ID", text: $draft.voice) }
            if draft.provider == .elevenLabs {
                Picker("Model", selection: $draft.model) {
                    Text("Multilingual v2").tag("eleven_multilingual_v2")
                    Text("Flash v2.5").tag("eleven_flash_v2_5")
                }
            }
            SecureField(custom ? "API Key (Optional)" : "Voice API Key", text: $key,
                        prompt: Text("Leave blank to keep the saved key"))
            HStack {
                Text(status.isEmpty ? "Keys are stored in Keychain." : status).font(.callout)
                Spacer()
                if speaker.provider == draft.provider {
                    Button("Remove Key") {
                        speaker.removeKey()
                        key = ""
                        status = speaker.problem == nil ? "Key removed" : ""
                    }.disabled(editing || (try? draft.account()) == nil)
                }
                Button(speaker.provider == draft.provider ? "Save" : "Use \(draft.provider.title)") {
                    if speaker.apply(draft, key: key) {
                        key = ""
                        editing = false
                        status = "Saved"
                    }
                }.disabled(!editing || (try? draft.account()) == nil)
            }
        }
        .onAppear { updated() }
        .onChange(of: draft) { updated() }
        .onChange(of: key) { updated() }
    }

    private func updated() {
        editing = !key.isEmpty || draft != speaker.service
        if editing { status = "" }
    }
}
