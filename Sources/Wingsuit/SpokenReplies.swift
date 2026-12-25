import AVFoundation
import KokoroCoreML
import Observation
import Foundation

enum ReplyVoice: String, CaseIterable, Sendable {
    case heart = "af_heart", michael = "am_michael"
    var title: String { self == .heart ? "Heart" : "Michael" }
}

enum PocketVoice: String, CaseIterable, Sendable {
    case alba, javert
    var title: String { self == .alba ? "Alba · Female" : "Javert · Male" }
}

enum SupertonicVoice: String, CaseIterable, Sendable {
    case f1 = "F1", f2 = "F2", f3 = "F3", f4 = "F4", f5 = "F5"
    case m1 = "M1", m2 = "M2", m3 = "M3", m4 = "M4", m5 = "M5"
    var title: String { rawValue + (rawValue.hasPrefix("F") ? " · Female" : " · Male") }
}

/// Load the managed pack off the main actor. Inference never downloads data.
actor ReplySynthesizer {
    private let directory: URL?
    private var engine: KokoroEngine?

    enum Problem: Error { case missingFiles, noAudio, output }

    init(directory: URL?) { self.directory = directory }

    func unload() { engine = nil }

    func prepare() throws {
        try Task.checkCancellation()
        if engine == nil {
            guard let directory, KokoroEngine.isDownloaded(at: directory) else { throw Problem.missingFiles }
            engine = try KokoroEngine(modelDirectory: directory)
        }
    }

    func stream(_ text: String, voice: ReplyVoice, rate: Double) throws -> AsyncStream<SpeakEvent> {
        try prepare()
        try Task.checkCancellation()
        guard let engine, engine.availableVoices.contains(voice.rawValue) else { throw Problem.missingFiles }
        // The player bounds its own look-ahead. A second wall-clock throttle in
        // the producer can starve the audio queue when inference takes longer.
        return try engine.speak(text, voice: voice.rawValue, speed: Float(rate), paceToRealtime: false)
    }
}

@MainActor
@Observable
final class SpokenReplies {
    private enum Key {
        static let enabled = "spokenReplies.enabled"
        static let provider = "spokenReplies.provider"
        static let voice = "spokenReplies.voice"
        static let pocketVoice = "spokenReplies.pocketVoice"
        static let supertonicVoice = "spokenReplies.supertonicVoice"
        static let rate = "spokenReplies.rate"
        static func removed(_ engine: ReplyProvider) -> String { "spokenReplies.removed." + engine.rawValue }
    }

    private let defaults: UserDefaults
    let kokoro: KokoroPack
    let pocket: PocketReplySpeech
    let supertonic: Supertonic3ReplySpeech
    private let synthesizer: ReplySynthesizer
    private(set) var removingKokoro = false
    private(set) var service: VoiceService
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var synthesis: Task<Void, Never>?
    @ObservationIgnored private var tail: Task<Void, Never>?
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var player: AVAudioPlayerNode?
    @ObservationIgnored private var pending = 0
    @ObservationIgnored private var receivedAll = false
    @ObservationIgnored private var bargeIn = false
    @ObservationIgnored private var onPlaybackEnd: (() -> Void)?
    /// Pause an active microphone and return a one-use resume action, if any.
    @ObservationIgnored var beforePreview: (() -> (() -> Void)?)?
    @ObservationIgnored var beforePlayback: (@MainActor () async -> Void)?

    var enabled: Bool {
        didSet {
            defaults.set(enabled, forKey: Key.enabled)
            defaults.set(provider.rawValue, forKey: Key.provider)
            if enabled { preload() } else { stop() }
        }
    }
    var listening = false {
        didSet { if listening && !bargeIn { stop() } }
    }
    /// Stop is available throughout synthesis. Show sound waves only during playback.
    private(set) var speaking = false
    private(set) var playing = false
    private(set) var problem: String?
    var provider: ReplyProvider {
        didSet {
            defaults.set(provider.rawValue, forKey: Key.provider)
            stop()
            service = VoiceService(provider, defaults: defaults)
            problem = nil
            preload()
        }
    }
    var pocketVoice: PocketVoice {
        didSet {
            defaults.set(pocketVoice.rawValue, forKey: Key.pocketVoice)
            defaults.set(provider.rawValue, forKey: Key.provider)
            stop()
            problem = nil
        }
    }
    var supertonicVoice: SupertonicVoice {
        didSet {
            defaults.set(supertonicVoice.rawValue, forKey: Key.supertonicVoice)
            defaults.set(provider.rawValue, forKey: Key.provider)
            stop()
            problem = nil
        }
    }
    var voice: ReplyVoice {
        didSet {
            defaults.set(voice.rawValue, forKey: Key.voice)
            defaults.set(provider.rawValue, forKey: Key.provider)
            problem = nil
            stop()
        }
    }
    var rate: Double {
        didSet {
            defaults.set(rate, forKey: Key.rate)
            defaults.set(provider.rawValue, forKey: Key.provider)
            stop()
        }
    }

    static let previewText = "Hi, this is Wingsuit. Your notes are ready, and your next meeting is at two."
    var speed: ReplySpeed { ReplySpeed(rate, for: provider) }

    init(defaults: UserDefaults = .standard, kokoro: KokoroPack = KokoroPack(),
         pocket: PocketReplySpeech = PocketReplySpeech(),
         supertonic: Supertonic3ReplySpeech = Supertonic3ReplySpeech()) {
        self.kokoro = kokoro
        synthesizer = ReplySynthesizer(directory: kokoro.directory)
        self.pocket = pocket
        self.supertonic = supertonic
        self.defaults = defaults
        let oldID = defaults.string(forKey: Key.voice)
        voice = oldID.flatMap(ReplyVoice.init(rawValue:)) ?? .heart
        pocketVoice = defaults.string(forKey: Key.pocketVoice).flatMap(PocketVoice.init(rawValue:)) ?? .alba
        supertonicVoice = defaults.string(forKey: Key.supertonicVoice).flatMap(SupertonicVoice.init(rawValue:)) ?? .f1
        // A retired choice never opts the owner into a service or a download.
        let stored = defaults.string(forKey: Key.provider)
        let savedProvider = stored.flatMap(ReplyProvider.init(rawValue:))
        let legacyKokoro = stored == nil && oldID.flatMap(ReplyVoice.init(rawValue:)) != nil && kokoro.installed
        let local = legacyKokoro ? .kokoro : Self.installedLocal(kokoro, pocket, supertonic)
        let initial = savedProvider ?? local ?? .supertonic
        enabled = defaults.bool(forKey: Key.enabled) && (savedProvider != nil || local != nil)
        if stored != nil && savedProvider == nil {
            defaults.set(local?.rawValue, forKey: Key.provider)
            if local == nil { defaults.set(false, forKey: Key.enabled) }
        }
        provider = initial
        service = VoiceService(initial, defaults: defaults)
        let saved = defaults.double(forKey: Key.rate)
        rate = ReplySpeed.normalized(saved)
    }

    private static func installedLocal(_ kokoro: KokoroPack, _ pocket: PocketReplySpeech,
                                       _ supertonic: Supertonic3ReplySpeech) -> ReplyProvider? {
        if supertonic.installed { return .supertonic }
        if kokoro.installed { return .kokoro }
        if pocket.installed { return .pocket }
        return nil
    }

    /// Browsing a service does not route any speech to it or read Keychain.
    func profile(_ engine: ReplyProvider) -> VoiceService {
        VoiceService(engine, defaults: defaults)
    }

    /// The editor holds the key only until this explicit Save. The saved
    /// profile contains voice settings and a validated endpoint, never a key.
    func apply(_ draft: VoiceService, key: String) -> Bool {
        guard draft.provider.usesService else { return false }
        stop()
        do {
            let account = try draft.account()
            let secret = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !secret.isEmpty {
                guard VoiceService.validKey(secret), KeyStore.saveSpeechKey(secret, account: account)
                else { throw VoiceService.Failure.authentication }
            }
            try draft.save(in: defaults)
            if provider != draft.provider { provider = draft.provider }
            service = draft
            problem = nil
            return true
        } catch {
            problem = (error as? VoiceService.Failure)?.message ?? "Couldn’t save these voice settings."
            return false
        }
    }

    func removeKey() {
        stop()
        guard let account = try? service.account(), KeyStore.removeSpeechKey(account: account) else {
            problem = "Couldn’t remove this voice key from Keychain."
            return
        }
        problem = nil
    }

    func preload() {
        guard enabled, provider == .kokoro, kokoro.installed, !removingKokoro else { return }
        Task(priority: .utility) { [weak self] in
            guard let self, !removingKokoro, kokoro.installed else { return }
            try? await synthesizer.prepare()
        }
    }

    func previouslyRemoved(_ target: ReplyProvider) -> Bool {
        defaults.bool(forKey: Key.removed(target))
    }

    /// Only an explicit, confirmed settings action removes a voice pack.
    /// Drain any pending Kokoro load before releasing its directory.
    func removeVoices(_ target: ReplyProvider) async {
        guard !speaking, !removingKokoro else { return }
        switch target {
        case .kokoro:
            guard kokoro.installed else { return }
            removingKokoro = true
            defer { removingKokoro = false }
            await synthesizer.unload()
            guard !speaking else { return }
            kokoro.remove()
            guard !kokoro.installed else { return }
        case .pocket:
            guard pocket.installed else { return }
            pocket.remove()
            guard !pocket.installed else { return }
        case .supertonic:
            guard supertonic.installed else { return }
            supertonic.remove()
            guard !supertonic.installed else { return }
        default: return
        }
        defaults.set(true, forKey: Key.removed(target))
        if provider == target {
            if let next = Self.installedLocal(kokoro, pocket, supertonic) { provider = next }
            else { enabled = false }
        }
    }

    func speak(_ text: String, allowingBargeIn: Bool = false, finished: (() -> Void)? = nil) {
        guard enabled else { return }
        play(text, allowingBargeIn: allowingBargeIn, finished: finished)
    }

    func preview() {
        let resume = beforePreview?()
        play(Self.previewText, finished: resume)
    }

    func stop() {
        onPlaybackEnd = nil
        generation &+= 1
        synthesis?.cancel()
        synthesis = nil
        tail?.cancel()
        tail = nil
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        pending = 0
        receivedAll = false
        bargeIn = false
        playing = false
        speaking = false
    }

    /// All providers keep the mic guard active while the last sound leaves
    /// the output device. Explicit cancellation invalidates this callback.
    private func drained(_ current: Int) {
        guard generation == current, tail == nil else { return }
        playing = false
        tail = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(160)) } catch { return }
            guard let self, generation == current, !Task.isCancelled else { return }
            let completion = onPlaybackEnd
            stop()
            completion?()
        }
    }

    private func play(_ words: String, allowingBargeIn: Bool = false, finished: (() -> Void)? = nil) {
        guard !listening || allowingBargeIn else { return }
        let text = ReplySpeechText.prose(words)
        guard !text.isEmpty else { finished?(); return }
        stop()
        onPlaybackEnd = finished
        let current = generation
        problem = nil
        bargeIn = allowingBargeIn
        speaking = true
        synthesis = Task { [weak self] in
            guard let self, generation == current, !Task.isCancelled else { return }
            if !allowingBargeIn { await beforePlayback?() }
            guard generation == current, !Task.isCancelled else { return }
            switch provider {
            case .kokoro: await playKokoro(text, generation: current)
            case .pocket, .supertonic, .openAI, .muse, .elevenLabs, .custom:
                await playPCM(text, generation: current)
            }
        }
    }

    private func playPCM(_ text: String, generation current: Int) async {
        let emit: @Sendable (Data) async throws -> Void = { [weak self] chunk in
            guard let self else { throw CancellationError() }
            try await self.enqueuePCM(chunk, generation: current)
        }
        do {
            if provider == .pocket || provider == .supertonic {
                guard provider == .pocket ? pocket.installed : supertonic.installed else {
                    problem = "Download the \(provider.title) voices in Voice settings first."
                    drained(current)
                    return
                }
                if provider == .pocket {
                    try await pocket.stream(text, voice: pocketVoice.rawValue, emit: emit)
                } else {
                    try await supertonic.stream(text, voice: supertonicVoice.rawValue, emit: emit)
                }
            } else {
                try await service.stream(text, emit: emit)
            }
            guard generation == current, !Task.isCancelled else { return }
            guard player != nil else { throw ReplySynthesizer.Problem.noAudio }
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            if case ReplySynthesizer.Problem.output = error {
                problem = Self.kokoroProblem(error)
            } else if provider == .pocket {
                problem = pocket.problem ?? "Pocket couldn’t finish speaking. Try another local voice."
            } else if provider == .supertonic {
                problem = supertonic.problem ?? "Supertonic couldn’t finish speaking. Try another local voice."
            } else {
                problem = (error as? VoiceService.Failure ?? .response).message
            }
        }
        receivedAll = true
        if pending == 0 { drained(current) }
    }

    private func enqueuePCM(_ data: Data, generation current: Int) async throws {
        guard !data.isEmpty, data.count <= 1_920_000, data.count.isMultiple(of: 2) else {
            throw VoiceService.Failure.response
        }
        // At most three quarter-second packets ahead. Backpressure reaches
        // the synthesizer so a long paragraph cannot accumulate in the player.
        for offset in stride(from: 0, to: data.count, by: 12_000) {
            while pending >= 3 {
                guard generation == current else { throw CancellationError() }
                try await Task.sleep(for: .milliseconds(20))
            }
            guard generation == current, !Task.isCancelled else { throw CancellationError() }
            let chunk = data.dropFirst(offset).prefix(12_000)
            try enqueue(Self.pcm(chunk), startsPassage: player == nil, generation: current)
        }
    }

    static func pcm(_ data: Data) throws -> AVAudioPCMBuffer {
        guard !data.isEmpty, data.count.isMultiple(of: 2), data.count <= 12_000,
              let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1),
              let audio = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
              let samples = audio.floatChannelData?[0] else { throw VoiceService.Failure.response }
        audio.frameLength = audio.frameCapacity
        data.withUnsafeBytes { bytes in
            for index in 0..<Int(audio.frameLength) {
                let value = bytes.loadUnaligned(fromByteOffset: 2 * index, as: Int16.self)
                samples[index] = Float(Int16(littleEndian: value)) / 32_768
            }
        }
        return audio
    }

    private func playKokoro(_ text: String, generation current: Int) async {
        do {
            guard kokoro.installed, !removingKokoro else { throw ReplySynthesizer.Problem.missingFiles }
            var heard = false
            for passage in ReplySpeechText.passages(text) {
                // Keep the next phrases ready without converting an entire long
                // reply to PCM in memory. Stop also cancels this bounded wait.
                while pending >= 3 { try await Task.sleep(for: .milliseconds(30)) }
                try Task.checkCancellation()
                let chunks = try await synthesizer.stream(passage, voice: voice, rate: speed.synthesis)
                var first = true
                for await event in chunks {
                    guard generation == current, !Task.isCancelled else { return }
                    switch event {
                    case .audio(let buffer):
                        guard buffer.frameLength > 0 else { continue }
                        try enqueue(buffer, startsPassage: first, generation: current)
                        first = false
                        heard = true
                    case .chunkFailed(let error): throw error
                    }
                }
                guard generation == current, !Task.isCancelled else { return }
                if first && passage.contains(where: { $0.isLetter || $0.isNumber }) {
                    throw ReplySynthesizer.Problem.noAudio
                }
            }
            guard heard else { throw ReplySynthesizer.Problem.noAudio }
        } catch {
            guard generation == current, !Task.isCancelled else { return }
            problem = Self.kokoroProblem(error)
        }
        // A later failed chunk must not stop an earlier one halfway through a word.
        receivedAll = true
        if pending == 0 { drained(current) }
    }

    static func kokoroProblem(_ error: Error) -> String {
        switch error {
        case ReplySynthesizer.Problem.missingFiles, KokoroError.voiceNotFound, KokoroError.modelsNotAvailable:
            "Choose an installed voice or download Kokoro in Voice settings."
        case ReplySynthesizer.Problem.noAudio:
            "Kokoro produced no speech for this reply."
        case ReplySynthesizer.Problem.output:
            "Couldn’t start speech playback. Check your audio output."
        default:
            "Kokoro couldn’t finish this reply. Try a shorter passage or another voice."
        }
    }

    private func enqueue(_ buffer: AVAudioPCMBuffer, startsPassage: Bool, generation current: Int) throws {
        if player == nil {
            let output = AVAudioEngine()
            let node = AVAudioPlayerNode()
            output.attach(node)
            if speed.playback != 1 {
                let tempo = AVAudioUnitTimePitch()
                tempo.rate = Float(speed.playback)
                output.attach(tempo)
                output.connect(node, to: tempo, format: buffer.format)
                output.connect(tempo, to: output.mainMixerNode, format: buffer.format)
            } else {
                output.connect(node, to: output.mainMixerNode, format: buffer.format)
            }
            output.prepare()
            do { try output.start() } catch { throw ReplySynthesizer.Problem.output }
            engine = output
            player = node
        }
        guard let player else { throw ReplySynthesizer.Problem.output }
        if startsPassage {
            // Let a newly opened route settle before the first consonant. Between
            // separate synthesis calls restore the short pause Kokoro uses internally.
            let frames = AVAudioFrameCount(buffer.format.sampleRate * 0.08)
            if let lead = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: frames),
               let channel = lead.floatChannelData?[0] {
                lead.frameLength = frames
                channel.update(repeating: 0, count: Int(frames))
                player.scheduleBuffer(lead, completionHandler: nil)
            }
        }
        pending += 1
        player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.generation == current else { return }
                self.pending -= 1
                if self.pending == 0 { self.playing = false }
                if self.receivedAll && self.pending == 0 { self.drained(current) }
            }
        }
        if !player.isPlaying { player.play() }
        playing = true
    }
}
