import Foundation

/// One gate drives both turn detection and the microphone indicator. RMS is
/// strongly concentrated near zero, so expand the quiet end of the range.
struct InputMeter {
    private var floor: Float = 0.004

    mutating func read(_ level: Float, seconds: Double) -> Float {
        guard level.isFinite, level >= 0, seconds.isFinite, seconds > 0 else { return 0 }
        let rms = min(1, level)
        // Follow quiet immediately. Limit how fast speech itself can raise
        // the noise floor, independent of the input device's buffer size.
        let rise = Float(1 - exp(-seconds / 8))
        floor = min(rms, floor + min(rms - floor, 0.012) * rise)
        let gate = max(0.006, floor * 3)
        return min(1, (max(0, rms - gate) / max(0.08, gate * 4)).squareRoot())
    }
}

/// The input tap must keep producing buffers even in complete silence. An
/// unexpected end of the current recognizer also means the mic needs recovery.
struct InputContinuity {
    private var lastBuffer = ContinuousClock.now
    var streamEnded = false
    private var renewals: [ContinuousClock.Instant] = []

    mutating func heard(seconds: Double, at time: ContinuousClock.Instant = .now) {
        if seconds.isFinite, seconds > 0 { lastBuffer = time }
    }

    func interrupted(at time: ContinuousClock.Instant = .now) -> Bool {
        streamEnded || lastBuffer.duration(to: time) >= .seconds(4)
    }

    enum Recovery: Equatable { case none, renewRecognizer, reconnect }

    /// A failed background pass can still finish a spoken turn from the audio
    /// it has buffered. Let that turn reach its normal pause. During silence,
    /// replace only the recognizer, keeping the device and held words intact.
    mutating func recovery(at now: ContinuousClock.Instant = .now, speaking: Bool) -> Recovery {
        guard interrupted(at: now) else { return .none }
        guard lastBuffer.duration(to: now) < .seconds(4) else { return .reconnect }
        guard !speaking else { return .none }
        renewals.removeAll { $0.duration(to: now) >= .seconds(20) }
        guard renewals.count < 2 else { return .reconnect }
        renewals.append(now)
        streamEnded = false
        return .renewRecognizer
    }
}

/// Decides whether a paused mic is still wanted. Only an existing, visible
/// listening session can resume. Explicit stops invalidate old audio callbacks.
struct ListeningSession {
    /// Only the opening that scheduled a delayed microphone start may resume it.
    private(set) var generation = UUID()
    private var paused: UUID?
    private var lastRestart: ContinuousClock.Instant?

    mutating func pausedForReply(wasListening: Bool) -> UUID? {
        paused = wasListening ? UUID() : nil
        return paused
    }

    mutating func end() {
        generation = UUID()
        paused = nil
        lastRestart = nil
    }

    mutating func takeResume(_ ticket: UUID?, visible: Bool, quitting: Bool) -> Bool {
        guard let ticket, paused == ticket else { return false }
        paused = nil
        return visible && !quitting
    }

    mutating func shouldReconnect(at now: ContinuousClock.Instant, active: Bool) -> Bool {
        guard active, lastRestart.map({ $0.duration(to: now) >= .seconds(20) }) ?? true else { return false }
        lastRestart = now
        return true
    }
}

/// Microphone and playback may overlap only with the owner's mic already on and
/// macOS echo cancellation active. Otherwise the existing pause/resume path applies.
extension ListeningSession {
    static func canInterrupt(listening: Bool, echoCancelled: Bool, visible: Bool) -> Bool {
        listening && echoCancelled && visible
    }
}

/// A burst of voice interrupts audio before transcription. Treat the entire
/// overlapping turn as ineligible for approval, including a delayed final.
struct ReplyOverlap {
    private let playbackWords: Set<String>
    private var voiced = 0.0
    private var echoTail: Double?
    private var continued = false

    init(reply: String) {
        playbackWords = Set(SpokenTurn.words(reply))
    }

    /// Returns true once. Brief clicks or widely separated noise do not accumulate.
    mutating func heard(speech: Bool, seconds: Double) -> Bool {
        if let echoTail {
            if speech && echoTail <= 0 { continued = true }
            self.echoTail = max(0, echoTail - seconds)
            return false
        }
        voiced = max(0, voiced + (speech ? seconds : -seconds))
        guard voiced >= Tuning.shortTurnMinimumSpeech else { return false }
        echoTail = 0.16
        return true
    }

    func accepts(_ text: String) -> Bool {
        if SpokenTurn.isStop(text) { return true }
        // No overlapping answer can authorize the card, even on a delayed final.
        guard continued, SpokenTurn.approvalAnswer(text) == nil else { return false }
        let words = SpokenTurn.words(text)
        let distinct = words.filter { !playbackWords.contains($0) }.count
        guard distinct > 0 else { return false }
        // Corrections often repeat the options just read aloud. Require an
        // explicit change of direction and at least two genuinely new words.
        if distinct * 2 >= words.count { return true }
        let correcting = (words.first == "no" && !playbackWords.contains("no")) ||
            (words.last == "instead" && !playbackWords.contains("instead"))
        return correcting && Set(words).subtracting(playbackWords).count >= 2
    }
}
