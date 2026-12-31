import CoreGraphics
import Foundation

/// What Wingsuit is doing, as the owner sees it: the eight states, shown the same way in every
/// style. The wings hold a posture for each (on the bar, on the microphone and on the notch
/// alike), the round button at the end of the bar shows a face for each, and a short line under
/// the bar appears only when Wingsuit is slow or blocked (`statusLine`). One value, worked out
/// from the state the app already keeps.
enum WingMood: String, CaseIterable, Sendable {
    /// Nothing is happening: the wings rest.
    case idle
    /// The microphone is live. The button carries its level, the wings stay steady.
    case listening
    /// The owner is speaking and their words are coming in.
    case hearing
    /// Waiting on the model. The wings settle slightly higher.
    case thinking
    /// Doing something on the Mac: one quick, short beat with each action.
    case acting
    /// Waiting for the owner to allow something or answer a question: raised high and held still.
    case waiting
    /// Just finished: one settle, then rest.
    case done
    /// Something went wrong: the wings droop until the owner has seen why.
    case problem

    /// The state's name, as the owner would say it.
    var title: String {
        switch self {
        case .idle: "Idle"
        case .listening: "Listening"
        case .hearing: "Hearing you"
        case .thinking: "Thinking"
        case .acting: "Acting"
        case .waiting: "Waiting for you"
        case .done: "Done"
        case .problem: "Problem"
        }
    }

    /// Works the mood out from what the app knows. The order matters: a question for the owner
    /// outranks everything; the owner's own voice coming in outranks the work, so they always see
    /// they are heard; work outranks a microphone that is merely on, which it is while the owner
    /// corrects a running task. `listening` means the microphone is really live, not only asked
    /// for, so the breath starts when listening does.
    static func derive(
        listening: Bool, hearing: Bool = false, working: Bool, status: String?, asking: Bool, problem: Bool,
        justFinished: Bool
    ) -> WingMood {
        if asking { return .waiting }
        if hearing && listening { return .hearing }
        if working { return isAction(status) ? .acting : .thinking }
        if listening { return .listening }
        if problem { return .problem }
        if justFinished { return .done }
        return .idle
    }

    /// The one short line under the bar, or nil. It appears only for slow or blocked moments:
    /// the microphone getting ready, a model starting or loading, Wingsuit holding back while the
    /// owner uses the Mac, a question waiting with nothing on screen to say so, or any step that
    /// has gone on for `Tuning.statusAfter` seconds. Otherwise the wings and the button say it.
    static func statusLine(mood: WingMood, status: String?, voiceStatus: String?, statusAge: Double,
                           questionShown: Bool) -> String? {
        // Show the short recording countdown before any other progress line.
        if let status, status.hasPrefix("Recording ") { return status }
        if let voiceStatus, !voiceStatus.isEmpty, !voiceStatus.hasPrefix("Getting ready") { return voiceStatus }
        if mood == .waiting { return questionShown ? nil : "Waiting for you" }
        guard let status, !status.isEmpty else { return nil }
        if isSlowByNature(status) || status.hasPrefix(OwnerInput.pausePrefix) { return status }
        return statusAge >= Tuning.statusAfter ? status : nil
    }

    /// Lines that always take a while: starting a model's server, loading a model.
    static func isSlowByNature(_ status: String) -> Bool {
        status.hasPrefix("Starting ") || status.hasPrefix("Loading ")
    }

    /// Whether a line from the task runner names an action on the Mac rather than looking,
    /// thinking or waiting.
    static func isAction(_ status: String?) -> Bool {
        guard let status else { return false }
        // Internal runner status only. Passive observation, recovery and model
        // preparation should not fire another action beat on each progress tick.
        let passive = ["Looking", "Thinking", "Checking", "Refreshing", "Updating",
                       "Preparing", "Waiting", "Watching", "Listening", "Paused"]
        return !isSlowByNature(status) && !passive.contains { status.hasPrefix($0) }
    }

    /// How long the settle of `done` lasts before the wings are simply at rest.
    static let doneDuration: Double = 0.9
    /// How long a change from one mood to the next takes to blend.
    static let blendDuration: Double = 0.24

    /// The posture the mood holds, `time` seconds after it began: how far the wings are raised
    /// above their resting angle (radians; negative lowers them) and how far they are rocked
    /// against each other (`tilt`: the left raised by it and the right lowered). A change of mood
    /// blends into this.
    func held(at time: Double) -> (lift: CGFloat, tilt: CGFloat) {
        switch self {
        case .idle, .done: return (0, 0)
        case .listening, .hearing: return (Tuning.listeningLift, 0)
        case .thinking: return (Self.thinkingLift, 0)
        case .acting:
            return (Self.actingLift, 0)
        case .waiting:
            return (Self.waitingLift, 0)
        case .problem:
            return (Self.problemLift, 0)
        }
    }

    /// A movement played once at the start of the mood, on top of the held posture and not
    /// blended, so it keeps its full snap: a short beat for each action, one settle when done.
    func kick(at time: Double) -> CGFloat {
        let t = CGFloat(max(time, 0))
        switch self {
        case .acting:
            return Self.beat(at: t)
        case .done:
            guard time < Self.doneDuration else { return 0 }
            return Self.doneLift * exp(-4.5 * t) * sin(9 * t)
        default:
            return 0
        }
    }

    // Activity belongs to the mic or Stop button. Wings settle after a transition.
    /// How long after it begins the mood still moves, if it settles by itself.
    var settlesAfter: Double {
        switch self {
        case .acting: max(Self.blendDuration, Self.beatDuration)
        case .done: Self.doneDuration
        default: Self.blendDuration
        }
    }

    // The postures, in radians above the resting angle.
    static let thinkingLift: CGFloat = 0.10
    static let actingLift: CGFloat = 0.08
    static let waitingLift: CGFloat = 0.38
    static let doneLift: CGFloat = 0.50
    static let problemLift: CGFloat = -0.40
    static let beatDuration: Double = 0.26

    /// The widest the wings ever reach from rest in any mood, for sizing what holds them.
    static let liftRange: ClosedRange<CGFloat> = (problemLift - 0.05)...(waitingLift + 0.05)

    /// One short beat: quickly up, a little past rest on the way down, and still.
    static func beat(at t: CGFloat) -> CGFloat {
        let d = CGFloat(beatDuration)
        guard t < d else { return 0 }
        let u = t / d
        if u < 0.3 { return 0.34 * easeOut(u / 0.3) }
        if u < 0.65 { return lerp(0.34, -0.09, easeInOut((u - 0.3) / 0.35)) }
        return lerp(-0.09, 0, easeOut((u - 0.65) / 0.35))
    }
}

/// The wings' posture over time as moods follow one another. Each change blends from wherever
/// the wings were to the new mood's own motion, so nothing jumps. A pure function of time, so
/// the frame-by-frame check draws exactly what the screen shows.
struct MoodClock {
    private(set) var mood: WingMood = .idle
    private(set) var since: Double = 0
    /// The posture at the moment of the last change, which the new mood blends away from.
    private var from: (lift: CGFloat, tilt: CGFloat) = (0, 0)

    init(mood: WingMood = .idle, at time: Double = 0) {
        self.mood = mood
        since = time
    }

    /// Changes the mood at `time`. `restart` begins the same mood again, for a new action.
    mutating func set(_ next: WingMood, at time: Double, restart: Bool = false) {
        guard next != mood || restart else { return }
        from = motion(at: time)
        mood = next
        since = time
    }

    /// Begins the mood again at `time`, blending in from rest: for wings that have just landed at
    /// rest, so they take over from the flying pair exactly where it stopped.
    mutating func startFromRest(at time: Double) {
        from = (0, 0)
        since = time
    }

    func motion(at time: Double) -> (lift: CGFloat, tilt: CGFloat) {
        let elapsed = time - since
        let target = mood.held(at: elapsed)
        let blend = smoothstep(0, 1, CGFloat(elapsed / WingMood.blendDuration))
        // A kick on top of a posture still on its way down from a higher one (a beat straight
        // after the owner allowed something) would reach past what the wings' windows are sized
        // for, so the lift is held inside that range.
        let lift = lerp(from.lift, target.lift, blend) + mood.kick(at: elapsed)
        let range = WingMood.liftRange
        return (min(max(lift, range.lowerBound), range.upperBound), lerp(from.tilt, target.tilt, blend))
    }

    /// Whether the wings are still moving at `time`, so a display link is needed.
    func isMoving(at time: Double) -> Bool {
        time - since < mood.settlesAfter + 0.05
    }
}
