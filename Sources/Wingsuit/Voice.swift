import AppKit
import AVFoundation
import CoreAudio
import TranscribeKit

/// Speech to text for the microphone, on this Mac, with TranscribeKit (Cohere Transcribe). The
/// model loads the first time the microphone is used and then stays loaded. Nothing is heard
/// except while the microphone button is on, and no audio leaves the Mac. The microphone runs
/// through macOS's voice processing where the devices allow it, so music and anything else the
/// Mac plays is taken out of what it hears (`Microphone`).
@MainActor
final class Voice {
    /// The transcription models on offer (the TranscribeKit session's recommendation for live
    /// dictation on a Mac: Nano by default, the 2B model for accuracy).
    enum Model: String, CaseIterable, Identifiable {
        case nano = "nano-8bit"
        case large = "2b-8bit-ne"

        var id: String { rawValue }
        var title: String { self == .nano ? "Nano" : "2B" }
        var size: String { self == .nano ? "473 MB" : "2.2 GB" }
        var summary: String { self == .nano ? "Fast, \(size), on this Mac." : "More accurate, \(size), on this Mac." }
    }

    enum Problem: Error {
        case microphoneDenied
        case noMicrophone
    }

    /// TranscribeKit 0.5 uses 0.3's files, whose variant names are the same as 0.2's. Pin them for
    /// discovery, preloading and explicit downloads so an older cache can't mask them.
    static let store = HuggingFaceModelStore(
        repository: "Pentode/cohere-transcribe-2.0-coreml",
        revision: "5dd4f0c51c7065d1be88742ce8776a73fcba7749",
        manifestSHA256: [
            Model.nano.rawValue: "22fa373e64cb811bc9d5ff1b8048681ac739a8599658ae2d1869eb839cdfd9e9",
            Model.large.rawValue: "a12c08d9d92429f491966bcce3fa756eaf042eb281e5c03960fab692364e0238",
        ]
    )
    nonisolated private static let modelKey = "voiceModel"

    nonisolated static func savedModel(in defaults: UserDefaults) -> Model {
        Model(rawValue: defaults.string(forKey: modelKey) ?? "") ?? .nano
    }

    nonisolated static var model: Model {
        get { savedModel(in: .standard) }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: modelKey) }
    }

    /// Whether a model's files are on this Mac already (TranscribeKit keeps them in Application
    /// Support, shared by every app that uses it).
    static var installedModels: Set<Model> {
        let files = try? store.downloadedModels()
        return Set((files ?? []).compactMap { $0.isCurrent ? Model(rawValue: $0.name) : nil })
    }

    static func isOnDisk(_ model: Model) -> Bool { installedModels.contains(model) }

    private var transcriber: Transcriber?
    private var loaded: Model?
    private var loading: (model: Model, task: Task<Void, Error>)?
    private var starting: UUID?
    private var microphone: Microphone?
    private var openingMic: Task<Microphone, Error>?
    private var closingMic: Task<Void, Never>?
    /// Set only for a reply being read over an already open, echo-cancelled mic.
    var audibleReply: String?
    var onBargeIn: (() -> Void)?
    private var overlap: ReplyOverlap?
    private var inputMonitor: Task<Void, Never>?
    private var input = InputContinuity()
    var onInterruption: (() -> Void)?
    /// The final pass failed. Keep the replacement recognizer listening, but
    /// do not release pending work as if the owner had simply been silent.
    var onRecognitionFailure: (() -> Void)?
    /// 0 in silence and after shutdown, up to 1 for louder speech.
    var onInputLevel: ((Float) -> Void)?
    /// First gated input of the turn, before transcription. Only pause here.
    /// A final turn, never the level signal, supplies the owner's intent.
    var onSpeechBegan: (() -> Void)?
    private var finishingSession: UUID?
    private var currentSpeech: Bool {
        let recent = lastVoice.map { Date().timeIntervalSince($0) < 1 } ?? false
        return recent || voiced >= Tuning.shortTurnMinimumSpeech || !spoken.isEmpty
    }
    private(set) var speechProgress: UInt64 = 0
    var midUtterance: Bool {
        if finishingSession == session { return true }
        guard microphone != nil else { return false }
        // A final pass may still be waiting for silence even when there are no partial words.
        return currentSpeech || !turns.pending.isEmpty || finalizing != nil
    }
    /// The input and output devices voice processing failed to start with (macOS cannot pair
    /// some, such as AirPods' microphone with the Mac's speakers), so the next start does not
    /// try again until they change. Forgotten when Wingsuit quits.
    private var echoFailedOn: String?
    /// The last line about the microphone handed to `onNote`, so History gets one per change.
    private var lastNote: String?
    /// Where the microphone's audio goes: the transcription of the turn being spoken.
    private var feed = AudioFeed()
    private var session = UUID()
    private var turns = TurnBuffer()
    private var finalizing: Task<String, Error>?
    /// The transcription of the turn being spoken now.
    private var live: LiveTranscription?
    /// That turn's audio, only while the owner has "Save My Dictations" on.
    private var recording: TurnRecording?
    private var sampleRate: Double = 16_000

    // Turn detection: the level of the room, when the owner last spoke, and for how long.
    private var meter = InputMeter()
    private var voiced: Double = 0
    private var lastVoice: Date?
    /// The words of the turn so far, to tell a finished sentence from one that trails off.
    private var spoken = ""
    /// More speech after a transcript update can turn a short command into a longer request.
    private var speechSinceUpdate = false
    /// How many transcription passes in a row have ended the turn with "stop".
    private var stopPasses = 0
    /// True while `listen(to:)` feeds a recording instead of the microphone (self-test only).
    private var replaying = false
    /// The owner's voice and pointer through the turn being spoken, for its pointing words.
    private var trail = Pointing.Trail()
    /// The same for the turn being transcribed for the last time while the next one begins.
    private var finalizingTrail = Pointing.Trail()
    /// A stop or an explicit live scroll was already handed on before the last pass.
    private var finalizingHandedOn = false

    /// The words of the turn being spoken, each time they change.
    var onText: ((String) -> Void)?
    /// The app allows the shorter silence only when idle, with no question awaiting an answer.
    var canShortenPause: () -> Bool = { false }
    /// A finished turn: the owner spoke and then paused, with the words in it that pointed
    /// ("this", "over there") and what the pointer was over then. Listening goes on.
    var onTurn: ((String, [Pointing], UUID?) -> Void)?
    // Capture the card at speech onset. Finishing speech recognition after another
    // card appeared must never authorize the new action.
    var activeReview: () -> UUID? = { nil }
    var onUnheardReview: (() -> Void)?
    private var spokenReview: UUID?
    private var finalizingReview: UUID?
    /// What is happening before listening can begin ("Getting ready…", a download), or nil.
    var onStatus: ((String?) -> Void)?
    /// A line for History when the microphone's set-up changes: whether macOS's echo
    /// cancellation is on, and the format it delivers.
    var onNote: ((String) -> Void)?

    var isListening: Bool { microphone != nil }

    /// Whether macOS's echo cancellation is taking what the Mac plays out of what the open
    /// microphone hears. Only then may spoken words answer Wingsuit's approval question.
    var echoCancelled: Bool { microphone?.cancelsEcho ?? false }

    /// Whether the microphone should try macOS's voice processing (`Tuning.echoCancellation`,
    /// unless this Mac's defaults turn it off).
    nonisolated static var cancelsEcho: Bool {
        UserDefaults.standard.object(forKey: "voiceEchoCancellation") as? Bool ?? Tuning.echoCancellation
    }

    /// Asks for the microphone if macOS has not been asked yet, loads the model, and starts a
    /// listening session: everything said is transcribed as it comes, and each time the owner
    /// pauses after speaking, the turn is handed to `onTurn` while listening continues.
    func start() async throws {
        try Task.checkCancellation()
        guard microphone == nil else { return }
        if starting != nil { cancel() }
        let token = UUID()
        starting = token
        session = token
        turns = TurnBuffer()
        feed = AudioFeed()
        defer { if starting == token { starting = nil } }
        // Permission, a shared model load and LiveTranscription.start can all
        // return after the composer closed or a newer microphone request began.
        func checkStart() throws {
            guard starting == token, !Task.isCancelled else { throw CancellationError() }
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            try checkStart()
            guard granted else { throw Problem.microphoneDenied }
        default: throw Problem.microphoneDenied
        }
        let transcriber: Transcriber
        do { transcriber = try await loadTranscriber() }
        catch {
            try checkStart()
            throw error
        }
        try checkStart()
        // The microphone opens and closes off the main thread: turning voice processing on builds
        // an audio device pairing the microphone with the speakers, which can take a moment.
        let report: @MainActor @Sendable (Float, Double) -> Void = { [weak self] level, seconds in
            guard self?.session == token else { return }
            self?.input.heard(seconds: seconds)
            self?.heard(level: level, over: seconds)
        }
        let opening = Task<Microphone, Error> { [feed, echoFailedOn] in
            // A route change can briefly leave the replacement device without
            // a valid format. Retry once, only while this start is still wanted.
            for attempt in 0...1 {
                try Task.checkCancellation()
                do {
                    return try await MicrophoneHost.shared.open(
                        feed: feed, echoCancellation: Self.cancelsEcho, skipEchoOn: echoFailedOn, level: report)
                } catch {
                    guard attempt == 0 else { throw error }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            throw Problem.noMicrophone
        }
        openingMic = opening
        let result = await opening.result
        // Stop owns an in-flight open, even when the audio device takes time to return.
        guard starting == token else { throw CancellationError() }
        openingMic = nil
        let microphone = try result.get()
        guard !Task.isCancelled else {
            closingMic = Task { await MicrophoneHost.shared.close(microphone) }
            throw CancellationError()
        }
        if microphone.echo == .unavailable { echoFailedOn = microphone.devices }
        self.microphone = microphone
        input = InputContinuity()
        meter = InputMeter()
        sampleRate = microphone.format.sampleRate
        let echo = switch microphone.echo {
        case .on: "on"
        case .off: "off"
        case .unavailable: "unavailable with these devices"
        case .micInUse: "off while another app uses the microphone"
        }
        let note = "microphone: echo cancellation \(echo) (\(microphone.format.channelCount) ch, \(Int(microphone.format.sampleRate)) Hz)"
        debugLog(note)
        if note != lastNote {
            lastNote = note
            onNote?(note)
        }
        await beginTurn(with: transcriber)
        do { try checkStart() } catch {
            // Only the startup that owns this turn may close the microphone and its feed.
            if starting == token { cancel() }
            throw error
        }
        // Even a silent room supplies audio buffers. A missing stream after
        // sleep or a device switch is different from a pause between words.
        inputMonitor?.cancel()
        inputMonitor = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, self.session == token, self.microphone != nil else { return }
                let speaking = self.currentSpeech
                switch self.input.recovery(speaking: speaking) {
                case .none: continue
                case .renewRecognizer:
                    let ended = self.live
                    await self.beginTurn(with: transcriber)
                    await ended?.cancel()
                case .reconnect:
                    self.onInterruption?()
                    return
                }
            }
        }
        onStatus?(nil)
    }

    /// Starts transcribing a new turn, and routes the microphone to it. With `previous`, the model also hears the turn
    /// before it, so that a sentence with a pause in it is understood as one.
    private func beginTurn(with transcriber: Transcriber, after previous: LiveTranscription? = nil) async {
        let live = LiveTranscription(
            transcriber: transcriber, sampleRate: sampleRate,
            options: TranscriptionOptions(language: .english, mode: .clean, vocabulary: DictationWords.saved()),
            after: previous
        )
        self.live = live
        recording = SavedDictations.on && !replaying ? TurnRecording(sampleRate: sampleRate) : nil
        input.streamEnded = false
        feed.set(live, recording: recording)
        // The new turn's clock starts with the audio it is fed.
        trail = Pointing.Trail()
        voiced = 0
        lastVoice = nil
        spokenReview = nil
        overlap = nil
        spoken = ""
        speechSinceUpdate = false
        stopPasses = 0
        await live.start()
        guard self.live === live, !Task.isCancelled else { return }
        Task { [weak self] in
            do {
                for try await update in live.updates {
                    // Only the turn being spoken shows; a finished turn's late updates do not.
                    guard let self, self.live === live else { continue }
                    // A silent stream can produce words, including "stop". A
                    // recognizer update alone must never end the session.
                    guard self.lastVoice != nil else { continue }
                    if self.spoken != update.text { self.speechProgress &+= 1 }
                    self.spoken = update.text
                    self.speechSinceUpdate = false
                    if let overlap = self.overlap, !overlap.accepts(update.text) { continue }
                    self.onText?(self.turns.joined(update.text))
                    guard self.live === live, !Task.isCancelled else { return }
                    // "Stop" ends the turn once it has been the last thing heard for a few passes
                    // in a row, without waiting for a quiet spell that music or a noisy room may
                    // never leave.
                    if SpokenTurn.isStop(update.text) {
                        self.stopPasses += 1
                        if self.stopPasses >= Tuning.stopPassesToEndTurn {
                            self.stopPasses = 0
                            Task {
                                guard self.live === live else { return }
                                await self.endTurn(saying: update.text)
                            }
                        }
                    } else {
                        self.stopPasses = 0
                    }
                }
            } catch {
                // A failed stream and one that ended unexpectedly both need recovery.
            }
            guard let self, self.live === live, self.microphone != nil,
                  !self.replaying, !Task.isCancelled else { return }
            // Normal turn changes install a new stream before the old finish
            // returns. Let the monitor handle this even during startup.
            self.input.streamEnded = true
        }
    }

    /// Turn detection uses the same input signal as the visible microphone.
    private func heard(level: Float, over seconds: Double) {
        guard microphone != nil || replaying else { return }
        let strength = meter.read(level, seconds: seconds)
        if !replaying { onInputLevel?(strength) }
        let speaking = strength > 0
        // Where the owner's pointer is, about every 0.1 s, for "this" and "there"; none while
        // Wingsuit has it for a click, drag or scroll of its own.
        trail.follow(speaking: speaking, over: seconds, pointer: Executor.holdsPointer ? nil : NSEvent.mouseLocation)
        // An isolated tap too short to finalize must not taint a later, separate answer.
        if speaking, let previous = lastVoice, Date().timeIntervalSince(previous) > 1,
           voiced < Tuning.shortTurnMinimumSpeech, spoken.isEmpty {
            lastVoice = nil
            voiced = 0
            overlap = nil
            recording?.speech(false)
        }
        if speaking, overlap == nil, let audibleReply, echoCancelled {
            overlap = ReplyOverlap(reply: audibleReply)
        }
        if overlap?.heard(speech: speaking, seconds: seconds) == true {
            onBargeIn?()
        }
        if speaking {
            // A correction can withdraw only the card visible at speech onset.
            // ReplyOverlap filters out every approval answer before delivery.
            let began = lastVoice == nil
            if began {
                spokenReview = activeReview()
                recording?.speech(true)
            }
            speechProgress &+= 1
            voiced += seconds
            lastVoice = Date()
            speechSinceUpdate = true
            if began, !replaying { onSpeechBegan?() }
        } else if finalizing == nil, let last = lastVoice, quietEnough(since: last) {
            let token = session
            let turn = live
            Task {
                // Another audio chunk, a revised transcript or an approval may have arrived.
                guard session == token, live === turn, lastVoice == last, quietEnough(since: last) else { return }
                await endTurn()
            }
        }
    }

    static func answerPause(after partial: String, moreSpeech: Bool) -> Double? {
        // Only shorten the wait before requesting a FINAL transcription. A
        // partial answer, even an exact "yes", never authorizes the action.
        if partial.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return Tuning.answerPauseWithoutWords
        }
        guard !moreSpeech, !trailsOff(partial), SpokenTurn.approvalAnswer(partial) != nil else { return nil }
        return Tuning.answerPause
    }

    private func quietEnough(since last: Date) -> Bool {
        let reviewing = overlap == nil && spokenReview != nil && spokenReview == activeReview() && turns.pending.isEmpty
        return turns.readyToFinish(voiced: voiced, silence: Date().timeIntervalSince(last), partial: spoken,
                                   moreSpeech: speechSinceUpdate, reviewing: reviewing,
                                   canShortenPause: canShortenPause())
    }

    /// Let the recognizer's punctuation and the pause set the boundary. A particular
    /// opening or last word never keeps a complete request waiting for another turn.
    static func pause(after words: String) -> Double {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if SpokenTurn.isStop(text) { return Tuning.turnPause }
        guard let last = text.last, !trailsOff(text) else { return Tuning.turnPauseUnfinished }
        return ".?!".contains(last) ? Tuning.conversationalPause : Tuning.turnPauseUnpunctuated
    }

    static func trailsOff(_ words: String) -> Bool {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.hasSuffix("…") || text.hasSuffix("...") || text.hasSuffix(",")
    }

    private static func normalized(_ words: String) -> String {
        words.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
    }

    /// TranscribeKit may finalize an incomplete phrase despite the longer pause.
    /// Hold the prefix locally until the next final transcript in this session.
    /// What the owner pointed at while saying the held words is held with them.
    @MainActor
    struct TurnBuffer {
        var pending = ""
        /// What the owner pointed at while saying the held words.
        var pendingPointing: [Pointing] = []
        /// What the owner pointed at in the words `consume` last handed on.
        private(set) var consumedPointing: [Pointing] = []

        /// Short speech can have a final transcript even when recognition produced no partial.
        /// An approval can shorten the wait for that final pass, never bypass it.
        func readyToFinish(voiced: Double, silence: Double, partial: String, moreSpeech: Bool,
                           reviewing: Bool, canShortenPause: Bool) -> Bool {
            let enoughSpeech = voiced >= Tuning.shortTurnMinimumSpeech
            guard enoughSpeech || (voiced > 0 && !partial.isEmpty) else { return false }
            if !moreSpeech, SpokenTurn.isStop(partial) { return silence >= Tuning.turnPause }
            if reviewing, enoughSpeech, let delay = Voice.answerPause(after: partial, moreSpeech: moreSpeech) {
                return silence >= delay
            }
            // Punctuation in an older transcript cannot end newer speech early.
            if moreSpeech { return silence >= Tuning.turnPauseUnfinished }
            guard silence >= Tuning.turnPause else { return false }
            return silence >= pause(after: partial, speechSinceUpdate: moreSpeech,
                                    canShortenPause: canShortenPause)
        }

        /// An idle microphone can use the usual sentence pause without waiting for
        /// punctuation. This pause never dispatches a partial transcript.
        func pause(after text: String, speechSinceUpdate: Bool, canShortenPause: Bool) -> Double {
            if canShortenPause, pending.isEmpty, !speechSinceUpdate, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !Voice.trailsOff(text) {
                return Tuning.turnPause
            }
            return Voice.pause(after: text)
        }

        /// Whether `joined` keeps the held words in front of the new ones (rather than a stop, or
        /// the owner saying the whole sentence again).
        func keepsPending(_ text: String) -> Bool {
            let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = Voice.normalized(next)
            if pending.isEmpty || SpokenTurn.isStop(next) {
                return false
            }
            if next.isEmpty { return true }
            return !(key == Voice.normalized(pending) || key.hasPrefix(Voice.normalized(pending) + " "))
        }

        func joined(_ text: String) -> String {
            let next = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard keepsPending(next) else { return next }
            return next.isEmpty ? pending : pending + " " + next
        }

        /// A delayed final may arrive after the owner starts speaking again
        /// or turns off the mic. A Stop always outranks the newer audio.
        mutating func holdUnlessStop(_ text: String, pointing: [Pointing]) -> String? {
            if SpokenTurn.isStop(text) { return consume(text, manual: true) }
            pendingPointing = (keepsPending(text) ? pendingPointing : []) + pointing
            pending = joined(text)
            return nil
        }

        mutating func consume(_ text: String, manual: Bool = false, pointing: [Pointing] = []) -> String {
            consumedPointing = []
            guard manual || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
            let carried = (keepsPending(text) ? pendingPointing : []) + pointing
            let combined = joined(text)
            let key = Voice.normalized(combined)
            pending = ""
            pendingPointing = []
            guard !key.isEmpty else { return "" }
            // When the owner ends the recording by hand there is no next turn.
            // The same noise, question and approval checks apply to these words.
            if !manual, Voice.trailsOff(combined), !SpokenTurn.isStop(combined) {
                pending = combined.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".…?!,")))
                pendingPointing = carried
                return ""
            }
            consumedPointing = carried
            return combined
        }
    }

    /// Hands the finished turn on and starts the next one, without stopping the microphone.
    /// A stop or explicit navigation command is handed on immediately. Its final pass is drained
    /// without dispatching the same words a second time.
    private func endTurn(saying immediate: String? = nil) async {
        guard let finished = live, let transcriber, finalizing == nil else { return }
        let token = session
        let overlap = self.overlap
        let recording = immediate == nil ? self.recording : nil
        let echoCancelled = self.echoCancelled
        let result = Task {
            let raw = try await finished.finish().text
            let text = overlap?.accepts(raw) == false ? "" : raw
            recording?.save(.init(heard: text, model: Self.model.rawValue, echoCancelled: echoCancelled, duringReply: overlap != nil))
            return text
        }
        finalizing = result
        // The finished turn's voice and pointer, before the next turn starts afresh.
        let finishedTrail = trail
        let review = turns.pending.isEmpty ? spokenReview : nil
        // A manual mic-off may combine this final with a second utterance.
        // Never carry review eligibility from playback into that joined text.
        finalizingReview = overlap == nil ? review : nil
        finalizingTrail = finishedTrail
        finalizingHandedOn = immediate != nil
        if let immediate {
            let words = turns.consume(immediate)
            if !words.isEmpty { onTurn?(words, [], review) }
            // Stopping may have closed the microphone.
            guard session == token else { return }
        }
        // Not after a command, nor after speech that may hold the reply being read aloud.
        await beginTurn(with: transcriber, after: immediate == nil && overlap == nil ? finished : nil)
        let final = await result.result
        guard session == token, !Task.isCancelled else { return }
        finalizing = nil
        guard immediate == nil else { return }
        guard case .success(let text) = final else {
            turns = TurnBuffer()
            onRecognitionFailure?()
            return
        }
        let pointing = finishedTrail.pointing(in: text)
        // If the owner resumed while recognition was finishing, join both
        // pieces before submitting. A partial or held "yes" cannot authorize.
        if !text.isEmpty, voiced >= Tuning.shortTurnMinimumSpeech {
            if let stop = turns.holdUnlessStop(text, pointing: pointing) { onTurn?(stop, [], review) }
            else { onText?(turns.joined(spoken)) }
            return
        }
        let complete = turns.consume(text, pointing: pointing)
        if !complete.isEmpty { onTurn?(complete, turns.consumedPointing, review) }
        else if !turns.pending.isEmpty { onText?(turns.joined(spoken)) }
        else {
            // A rejected or empty final must not leave a partial looking like a sent turn.
            if spoken.isEmpty { onText?("") }
            if let current = activeReview(), review == current || overlap != nil { onUnheardReview?() }
        }
    }

    /// For the voice recording test (WINGSUIT_VOICE_RECORDING): plays a recording through the
    /// same turn detection and transcription as the microphone, at real speed, and returns the
    /// turns heard, each with its pointing words and how far into the recording it was handed on.
    func listen(to samples: [Float], sampleRate: Double) async throws -> [(text: String, pointing: [Pointing], at: Double?)] {
        session = UUID()
        self.turns = TurnBuffer()
        feed = AudioFeed()
        let transcriber = try await loadTranscriber(quietly: true)
        self.sampleRate = sampleRate
        var turns: [(text: String, pointing: [Pointing], at: Double?)] = []
        var index = 0
        let receiver = onTurn
        defer { onTurn = receiver }
        onTurn = { text, pointing, review in
            turns.append((text, pointing, Double(index) / sampleRate))
            receiver?(text, pointing, review)
        }
        replaying = true
        await beginTurn(with: transcriber)
        let piece = 4096
        while index < samples.count {
            let chunk = Array(samples[index..<min(index + piece, samples.count)])
            feed.append(chunk)
            var sum: Float = 0
            for sample in chunk { sum += sample * sample }
            heard(level: (sum / Float(chunk.count)).squareRoot(), over: Double(chunk.count) / sampleRate)
            index += piece
            try await Task.sleep(for: .seconds(Double(chunk.count) / sampleRate))
        }
        replaying = false
        if let live {
            let lastTrail = trail
            let rest = (try? await live.finish())?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !rest.isEmpty { turns.append(("(left at the end) " + rest, lastTrail.pointing(in: rest), nil)) }
        }
        if !self.turns.pending.isEmpty { turns.append(("(held for more) " + self.turns.pending, self.turns.pendingPointing, nil)) }
        return turns
    }

    /// Take over an in-flight final pass in the same main-actor turn that turns the mic off.
    /// Otherwise the normal receiver can drop its result before this method captures it.
    func finish(deliver: @escaping (String, [Pointing], Bool, UUID?) -> Void) {
        guard microphone != nil, let live else { return }
        let echoCancelled = self.echoCancelled
        var buffer = turns
        // A stop or live scroll dispatched before the last pass is never replayed.
        let previous = finalizingHandedOn ? nil : finalizing
        let previousTrail = finalizingTrail, lastTrail = trail
        // A manual stop can race the first audio-level callback. Do not submit
        // an uncorroborated final from playback in that window.
        let overlap = self.overlap ?? audibleReply.map { ReplyOverlap(reply: $0) }
        let recording = self.recording
        let review: UUID?
        if !buffer.pending.isEmpty { review = nil }
        else if previous == nil { review = spokenReview }
        else {
            review = overlap == nil && (lastVoice == nil || finalizingReview == spokenReview) ? finalizingReview : nil
        }
        stopAudio()
        self.live = nil
        finishPending({
            if let previous {
                let text: String
                do { text = try await previous.value }
                catch {
                    Task { await live.cancel() }
                    throw error
                }
                if let stop = buffer.holdUnlessStop(text, pointing: previousTrail.pointing(in: text)) {
                    Task { await live.cancel() }
                    return (stop, [])
                }
            }
            let raw = try await live.finish().text
            let final = overlap?.accepts(raw) == false ? "" : raw
            recording?.save(.init(heard: final, model: Self.model.rawValue, echoCancelled: echoCancelled, duringReply: overlap != nil))
            let text = buffer.consume(final, manual: true, pointing: lastTrail.pointing(in: final))
            return (text, buffer.consumedPointing)
        }) { text, pointing in
            deliver(text, pointing, echoCancelled, review)
        }
    }

    /// Turning off the microphone still owes the task a final transcription.
    /// Stop or a new session invalidates that delivery even while the mic is off.
    @discardableResult
    func finishPending(_ read: @escaping @MainActor () async throws -> (String, [Pointing]),
                       deliver: @escaping (String, [Pointing]) -> Void) -> Task<Void, Never> {
        let token = session
        finishingSession = token
        return Task { [weak self] in
            let result = try? await read()
            guard let self, self.session == token else { return }
            self.finishingSession = nil
            guard !Task.isCancelled else { return }
            guard let (text, pointing) = result else { self.onRecognitionFailure?(); return }
            if !text.isEmpty { deliver(text, pointing) }
        }
    }

    /// Ends the session and drops what was being said.
    func cancel() {
        starting = nil
        stopAudio()
        guard let live else { return }
        self.live = nil
        Task { await live.cancel() }
    }

    private func stopAudio() {
        inputMonitor?.cancel()
        inputMonitor = nil
        session = UUID()
        turns = TurnBuffer()
        finalizing = nil
        voiced = 0
        lastVoice = nil
        spokenReview = nil
        spoken = ""
        feed.set(nil)
        recording = nil
        audibleReply = nil
        overlap = nil
        if let openingMic {
            openingMic.cancel()
            closingMic = Task {
                if let opened = try? await openingMic.value { await MicrophoneHost.shared.close(opened) }
            }
            self.openingMic = nil
        } else if let microphone {
            closingMic = Task { await MicrophoneHost.shared.close(microphone) }
        }
        microphone = nil
        onInputLevel?(0)
    }

    /// Wait for the device itself before starting playback without echo cancellation.
    func waitForMicClose() async {
        await closingMic?.value
    }

    /// Loads the model ahead of time, without a word on screen, so the microphone starts at once.
    /// Only for a model already on this Mac: never downloads.
    func preload() async {
        guard transcriber == nil, loading == nil, Self.isOnDisk(Self.model) else { return }
        _ = try? await loadTranscriber(quietly: true)
    }

    private func loadTranscriber(quietly: Bool = false) async throws -> Transcriber {
        try Task.checkCancellation()
        let model = Self.model
        if let transcriber, loaded == model { return transcriber }
        if !quietly && !Self.isOnDisk(model) { onStatus?("Downloading voice…") }
        // A preload and a mic request can overlap. Share only the model work,
        // never the authorization, live turn or audio engine.
        if loading?.model != model {
            loading?.task.cancel()
            transcriber = nil
            let task = Task<Void, Error> { [self] in
                let ready = try await Transcriber(model: model.rawValue, store: Self.store) { [weak self] progress in
                    guard let download = progress.download else { return }
                    let percent = Int(download.fractionCompleted * 100)
                    Task { @MainActor [weak self] in
                        guard let self, self.starting != nil, self.loading?.model == model else { return }
                        self.onStatus?("Downloading voice\u{2026} \(percent)%")
                    }
                }
                try Task.checkCancellation()
                guard Self.model == model else { throw CancellationError() }
                self.transcriber = ready
                self.loaded = model
            }
            loading = (model, task)
        }
        guard let pending = loading else { throw CancellationError() }
        defer { if loading?.task == pending.task { loading = nil } }
        try await pending.task.value
        try Task.checkCancellation()
        guard let transcriber, loaded == model else { throw CancellationError() }
        return transcriber
    }

    /// Resolve a complete install locally first. Only missing files need the network.
    func download(_ model: Model, onProgress: @escaping @MainActor (Int) -> Void) async throws {
        _ = try await Self.store.directory(for: model.rawValue) { progress in
            let percent = Int(progress.fractionCompleted * 100)
            Task { @MainActor in onProgress(percent) }
        }
    }

    /// Forgets the loaded model, after the owner picks another.
    func unload() {
        cancel()
        loading?.task.cancel()
        loading = nil
        transcriber = nil
        loaded = nil
    }
}

/// Only a clear answer with echo cancellation can approve an action. A model question takes
/// information, never permission. Leave the meaning of requests and corrections to the model.
enum SpokenTurn: Equatable {
    /// Stop everything: "stop", "cancel", "never mind", with or without "Wingsuit" or "please".
    case stop
    /// Yes to Wingsuit's approval question on screen: "yes", "yes, do it", "go ahead", "send it".
    case approve
    /// No to it: "no", "don't", "not now".
    case decline
    /// The answer to the model's question, one word or many.
    case answer
    /// Words for the task in hand, or a new request.
    case request
    /// Noise, fillers or an answer that could have come from the Mac's speakers.
    case ignore

    /// `approvalPending`: Wingsuit's own approval question is on screen. `echoCancelled`: macOS's
    /// echo cancellation was on for the microphone that heard the words, so nothing the Mac played
    /// is in them. Without it a spoken yes or no is not used; only a click (or typing) answers.
    /// `micOff`: the words were left when the owner turned the microphone off, which ends them
    /// on purpose. Where these words go is decided in `OwnerWords.route`.
    static func of(_ text: String, taskRunning: Bool, questionPending: Bool,
                   approvalPending: Bool = false, echoCancelled: Bool = false, micOff: Bool = false) -> SpokenTurn {
        if isStop(text) { return .stop }
        if approvalPending, let yes = approvalAnswer(text) {
            return echoCancelled ? (yes ? .approve : .decline) : .ignore
        }
        let words = words(text)
        // An answer to the model's question: anything but hesitation and sung sounds, so "Yeah."
        // and "Mhm." answer it too.
        if questionPending {
            return words.contains { !fillers.contains($0) || answeringFillers.contains($0) } ? .answer : .ignore
        }
        let meaningful = words.filter { !fillers.contains($0) }
        guard !meaningful.isEmpty else { return .ignore }
        // Without echo cancellation, a lone word from the speakers could redirect the task.
        // Manually ending an idle recording still submits the owner's last words.
        if !echoCancelled, taskRunning || !micOff,
           Set(meaningful).count < Tuning.wordsWithoutEchoCancellation { return .ignore }
        return .request
    }

    /// Only a complete answer can decide an approval. A word that occurs in a
    /// different answer (for example "not" in "not now") never counts as padding.
    static func approvalAnswer(_ text: String) -> Bool? {
        var answer = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "’", with: "'").replacingOccurrences(of: "mm-hmm", with: "mm hmm")
        if answer.last == "." || answer.last == "!" { answer.removeLast() }
        guard !answer.isEmpty, answer.last != ",",
              answer.allSatisfy({ $0.isLetter || " ,'".contains($0) }) else { return nil }
        var parts = answer.split { $0 == " " || $0 == "," }.map(String.init)[...]
        guard !parts.isEmpty, parts.count <= 8 else { return nil }
        while let first = parts.first, parts.count > 1,
              ["hey", "wingsuit", "um", "oh"].contains(first) || first == parts.dropFirst().first ||
              (first == "uh" && parts.dropFirst().first != "huh") {
            parts.removeFirst()
        }
        while let last = parts.last, parts.count > 1, ["wingsuit", "please", "thanks"].contains(last) {
            parts.removeLast()
        }
        if parts.suffix(2).elementsEqual(["thank", "you"]) { parts = parts.dropLast(2) }
        if parts.first == "please", parts.count > 1, parts.last != "do" { parts = parts.dropFirst() }
        let phrase = parts.joined(separator: " ")
        if declining.contains(phrase) { return false }
        if approving.contains(phrase) || directions.contains(phrase) { return true }

        // Acknowledgment followed by a complete instruction, e.g. "Yep, send it."
        guard let lead = parts.first else { return nil }
        let rest = parts.dropFirst().joined(separator: " ")
        if ["no", "nope", "nah"].contains(lead), declining.contains(rest) { return false }
        if ["ok", "okay", "alright"].contains(lead), approving.contains(rest) { return true }
        if approving.contains(lead), directions.contains(rest) { return true }
        return nil
    }

    private static let approving: Set<String> = [
        "yes", "yeah", "yea", "ya", "yep", "yup", "sure", "mhm", "mm hmm", "uh huh", "absolutely", "definitely",
        "ok", "okay", "alright", "approved", "confirmed", "sounds good", "looks good", "that's fine", "fine",
        "correct", "right", "of course", "affirmative", "sure thing", "i said yes", "yeah i said yes", "yes i said yes",
        "i approve", "yes i approve", "i approve it",
    ]

    private static let directions: Set<String> = [
        "go", "go ahead", "go for it", "go do that", "go do it", "do it", "do that", "send it", "send",
        "run it", "run", "approve", "confirm", "please do", "proceed", "continue", "carry on",
    ]

    private static let declining: Set<String> = [
        "no", "nope", "nah", "don't", "do not", "don't do it", "don't do that", "do not do it", "don't send it",
        "don't run it", "not now", "not yet", "never mind", "skip", "skip it", "cancel",
        "negative", "hold on", "wait", "stop", "i said no", "no i said no", "i decline",
    ]

    /// Whether `text` is "stop", "stop it", "cancel", "cancel that" or "never mind", also as
    /// "Wingsuit, stop", "okay stop please" or "stop, stop". Spoken (`lastSentence`), only the last
    /// sentence counts, so "Open Safari and search. Stop." stops; typed, the whole text must be the
    /// stop, so "Find the meeting. Cancel that." is a correction to the task. "Stops" counts: the
    /// transcriber sometimes hears "Wingsuit, stop" that way, and a stop heard wrongly only ends
    /// work early. "Cancel it" does not: it usually means something on screen.
    static func isStop(_ text: String, lastSentence: Bool = true) -> Bool {
        let sentences = text.split { ".!?\u{2026};".contains($0) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        var words = lastSentence ? words(sentences.last ?? "") : words(text)
        while words.count > 1, let first = words.first, ["hey", "ok", "okay", "wingsuit", "please", "um", "uh", "oh", "no"].contains(first) {
            words.removeFirst()
        }
        while words.count > 1, let last = words.last, ["please", "now", "wingsuit"].contains(last) {
            words.removeLast()
        }
        let phrase = words.enumerated().filter { $0.offset == 0 || words[$0.offset - 1] != $0.element }.map(\.element)
        return ["stop", "stops", "stop it", "stop that", "cancel", "cancel that", "never mind", "nevermind"]
            .contains(phrase.joined(separator: " "))
    }

    /// Fillers that still answer the model's question: an affirmative "yeah" or "mhm" is an answer,
    /// though too slight to join a running task or to approve anything.
    static let answeringFillers: Set<String> = ["yeah", "yea", "ya", "mhm"]

    /// Lowercased words, with punctuation gone and apostrophes kept ("don't" is one word).
    static func words(_ text: String) -> [String] {
        text.lowercased().replacingOccurrences(of: "\u{2019}", with: "'")
            .split { !($0.isLetter || $0.isNumber || $0 == "'") }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "'")) }
            .filter { !$0.isEmpty }
    }

    /// Sounds and interjections that say nothing on their own, in speech or in a song.
    static let fillers: Set<String> = [
        "um", "uh", "umm", "uhh", "erm", "er", "ah", "aah", "oh", "ooh", "oo", "eh", "hm", "hmm", "mm", "mmm",
        "mhm", "huh", "ha", "haha", "la", "na", "da", "yeah", "yea", "ya", "yo", "whoa", "woah", "wo", "hey", "ay", "ayy",
    ]

}

/// The microphone's audio, routed to the current turn's transcription and, when the owner saves
/// dictations, its recording. The audio thread appends; the main thread swaps them between turns.
final class AudioFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var target: LiveTranscription?
    private var recording: TurnRecording?

    func set(_ live: LiveTranscription?, recording: TurnRecording? = nil) {
        lock.withLock {
            target = live
            self.recording = recording
        }
    }

    func append(_ samples: [Float]) {
        let (live, recording) = lock.withLock { (target, self.recording) }
        live?.append(samples)
        recording?.append(samples)
    }
}

/// The open microphone: an audio engine whose input feeds the turn being transcribed.
///
/// Where the devices allow it, the input runs through macOS's voice processing, which takes
/// what the Mac itself is playing (music, a video, Wingsuit's spoken replies) out of what the
/// microphone hears, and suppresses steady noise. macOS lowers other audio while voice processing
/// runs; Wingsuit asks for the least it allows and none of the extra lowering while someone talks,
/// so the owner's music keeps its volume as far as macOS lets it. Voice processing changes the
/// input's format (often several channels at 44.1 kHz instead of one at 48 kHz); the first channel
/// carries the processed voice, and TranscribeKit resamples whatever rate it is given.
///
/// The microphone opens plain, as before, when voice processing cannot start (macOS cannot pair
/// some microphones with some speakers), and when another app is already using the microphone:
/// one app's voice processing has been reported to cut off another's input, and a call must not
/// lose its microphone to Wingsuit.
///
/// Opened and closed only through `MicrophoneHost`, off the main actor.
final class Microphone: @unchecked Sendable {
    /// Whether macOS's voice processing (echo cancellation) is on, and if not, why.
    enum Echo: Equatable {
        case on
        /// Turned off in `Tuning` or this Mac's defaults.
        case off
        /// Voice processing did not start with this pair of devices (now or on an earlier try).
        case unavailable
        /// Another app was using the microphone.
        case micInUse
    }

    let engine: AVAudioEngine
    let format: AVAudioFormat
    let echo: Echo
    /// The default input and output devices it opened with.
    let devices: String

    var cancelsEcho: Bool { echo == .on }

    private init(engine: AVAudioEngine, format: AVAudioFormat, echo: Echo, devices: String) {
        self.engine = engine
        self.format = format
        self.echo = echo
        self.devices = devices
    }

    /// Opens the default microphone and starts it: with voice processing when `echoCancellation`
    /// and it starts, otherwise plain. Voice processing is not tried with `skipEchoOn`, the
    /// devices it already failed with. `level` gets each piece's loudness and length, on the main
    /// actor, for turn detection.
    fileprivate static func open(feed: AudioFeed, echoCancellation: Bool, skipEchoOn: String?,
                                 level: @escaping @MainActor @Sendable (Float, Double) -> Void) throws -> Microphone {
        let devices = defaultDevices()
        var echo = Echo.off
        if echoCancellation {
            if devices == skipEchoOn {
                echo = .unavailable
            } else if inputInUseElsewhere() {
                echo = .micInUse
            } else {
                do { return try open(feed: feed, voiceProcessing: true, echo: .on, devices: devices, level: level) }
                catch {
                    debugLog("voice processing did not start (\(error)); listening without it")
                    echo = .unavailable
                }
            }
        }
        return try open(feed: feed, voiceProcessing: false, echo: echo, devices: devices, level: level)
    }

    private static func open(feed: AudioFeed, voiceProcessing: Bool, echo: Echo, devices: String,
                             level: @escaping @MainActor @Sendable (Float, Double) -> Void) throws -> Microphone {
        let engine = AVAudioEngine()
        let input = engine.inputNode
        if voiceProcessing {
            // Only while the engine is stopped. It turns voice processing on for the output too,
            // which plays nothing here: Wingsuit's engine only listens.
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
        }
        // Read after voice processing is set: it changes the format.
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw Voice.Problem.noMicrophone }
        // Request ~21 ms at 48 kHz so a spoken interruption can hold the
        // current action promptly. Metering always uses the delivered duration.
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: tap(feed: feed, format: format, level: level))
        do {
            engine.prepare()
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            if voiceProcessing { try? input.setVoiceProcessingEnabled(false) }
            throw error
        }
        return Microphone(engine: engine, format: format, echo: echo, devices: devices)
    }

    fileprivate func close() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    /// The audio thread calls this. It passes the first channel on (the processed voice when
    /// voice processing is on) and reports how loud the piece was and how long, for turn
    /// detection. The length comes from each piece: macOS does not always deliver the size asked.
    private static func tap(feed: AudioFeed, format: AVAudioFormat,
                            level report: @escaping @MainActor @Sendable (Float, Double) -> Void) -> AVAudioNodeTapBlock {
        let stride = format.isInterleaved ? Int(format.channelCount) : 1
        let rate = format.sampleRate
        return { buffer, _ in
            guard let channel = buffer.floatChannelData?[0] else { return }
            let count = Int(buffer.frameLength)
            let samples = stride == 1 ? Array(UnsafeBufferPointer(start: channel, count: count))
                : (0..<count).map { channel[$0 * stride] }
            feed.append(samples)
            var sum: Float = 0
            for sample in samples { sum += sample * sample }
            let level = samples.isEmpty ? 0 : (sum / Float(samples.count)).squareRoot()
            let seconds = Double(count) / rate
            Task { @MainActor in report(level, seconds) }
        }
    }

    private static func device(_ selector: AudioObjectPropertySelector) -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    /// The default input and output devices, to remember which pair voice processing failed with.
    private static func defaultDevices() -> String {
        "\(device(kAudioHardwarePropertyDefaultInputDevice)) \(device(kAudioHardwarePropertyDefaultOutputDevice))"
    }

    /// Whether another app is recording from a microphone now. Asked app by app (macOS keeps an
    /// audio record for each process), so neither Wingsuit's own microphone nor music playing
    /// through a headset whose microphone is idle counts, as both did with the device's own
    /// "running somewhere" flag.
    static func inputInUseElsewhere() -> Bool {
        othersRecording(recordingProcesses(), me: getpid())
    }

    /// Whether any process but `me` is recording, from (process, recording) pairs.
    static func othersRecording(_ processes: [(pid: pid_t, recording: Bool)], me: pid_t) -> Bool {
        processes.contains { $0.pid != me && $0.recording }
    }

    /// Every process macOS has an audio record for, and whether it is recording now.
    private static func recordingProcesses() -> [(pid: pid_t, recording: Bool)] {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &objects) == noErr else { return [] }
        return objects.compactMap { object in
            var pid = pid_t(0), recording = UInt32(0)
            var pidSize = UInt32(MemoryLayout<pid_t>.size), recordingSize = UInt32(MemoryLayout<UInt32>.size)
            var pidAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID,
                                                        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var inputAddress = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                          mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            guard AudioObjectGetPropertyData(object, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  AudioObjectGetPropertyData(object, &inputAddress, 0, nil, &recordingSize, &recording) == noErr else { return nil }
            return (pid, recording != 0)
        }
    }
}

/// Holds the one microphone engine Wingsuit has open, off the main actor. Opening closes the one
/// before, so two engines never overlap: a second voice-processing engine could fail to start, or
/// take the microphone from the first.
actor MicrophoneHost {
    static let shared = MicrophoneHost()
    private var current: Microphone?

    func open(feed: AudioFeed, echoCancellation: Bool, skipEchoOn: String?,
              level: @escaping @MainActor @Sendable (Float, Double) -> Void) throws -> Microphone {
        try Task.checkCancellation()
        current?.close()
        current = nil
        let microphone = try Microphone.open(feed: feed, echoCancellation: echoCancellation, skipEchoOn: skipEchoOn, level: level)
        current = microphone
        return microphone
    }

    /// Closes `microphone` if it is still the one open; a newer one is left alone.
    func close(_ microphone: Microphone) {
        guard current === microphone else { return }
        microphone.close()
        current = nil
    }
}
