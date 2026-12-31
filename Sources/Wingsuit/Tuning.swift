import CoreGraphics

/// The numbers that decide how the wings sit and fly. Lengths are points, angles radians.
/// These are the values to change when the look is judged on the real screen.
enum Tuning {
    // Estimate the camera cutout's position and height within the band macOS reports.
    static let pillCenterFromTop: CGFloat = 21
    static let pillHeight: CGFloat = 27

    // At rest, attached to the cutout.
    static let restWingHeight: CGFloat = 34
    static let restLift: CGFloat = -0.30
    /// How far each wing's root reaches into the cutout band, so no gap can show.
    static let rootOverlap: CGFloat = 5

    // When macOS shows something beside the cutout (the orange dot while a microphone is in
    // use), the black shape is widened to take it in and the wings move out to its ends.
    static let voidHeight: CGFloat = 31
    /// A strip this close to the black shape counts as part of it.
    static let voidJoin: CGFloat = 14

    /// While Wingsuit's own microphone is on, macOS shows its orange privacy dot just right of
    /// the cutout, in a system window above every app's. The right wing on the notch moves this
    /// much further out then, so the dot never sits on its root.
    static let privacyDotAllowance: CGFloat = 30

    // At rest on a screen with no cutout: floating under the menu bar.
    static let floatingWingHeight: CGFloat = 40
    static let floatingDrop: CGFloat = 30

    // The flight between the Dock icon and the resting place.
    /// How long the flying wings rest exactly over the icon's own while the Dock redraws it, at
    /// lift-off and at landing.
    static let dockHandover: Double = 0.06
    /// Within this distance of the Dock icon each wing moves onto its place in the icon.
    static let dockingDistance: CGFloat = 36
    /// How much larger the wings get mid-flight: 1 doubles them.
    static let flightSwell: CGFloat = 1.1
    static let flightDuration: Double = 0.50
    /// Return spacing is timed, so an off-centre bar folds at the same rate as a centred one.
    static let returnFold: CGFloat = 0.44
    static let returnDocking: CGFloat = 0.82
    /// Let the pair clear the notch before the first strong beat.
    static let returnBeatStart: CGFloat = 0.12
    static let returnBeatFull: CGFloat = 0.34
    static let returnSamplesPerSecond: Double = 240
    static let settleDuration: Double = 0.30
    /// Rising ends a quarter beat late on purpose, with the wings raised.
    static let wingbeats: Double = 2.25
    static let launchBeat: CGFloat = 0.72
    static let landingBeat: CGFloat = 0.22
    /// The share of the climb spent getting going, so the wings are seen leaving the icon.
    static let launchRunUp: CGFloat = 0.08
    /// How sharply the flight slows as it arrives: 3 is abrupt, 2 is gentle.
    static let arrivalEase: CGFloat = 2.3
    /// Within this distance of the resting place the pair parts around the cutout.
    static let partingDistance: CGFloat = 90

    /// With "Start listening on open", the microphone and the listening breath begin this long
    /// after the wings have landed, never during the flight: starting the microphone holds the
    /// main thread for a moment, and a breath begun mid-flight made the landing stutter.
    static let listenAfterLanding: Double = 0.12

    // Postures.
    /// A single listening pose stays steady between words.
    static let listeningLift: CGFloat = 0.16
    static let hearingLift = listeningLift
    /// The wings keep showing "hearing you" this long after the last new words, so a short
    /// pause between words does not flicker back to plain listening.
    static let hearingHold: Double = 1.1
    static let indicatorBlend = 0.16
    static let meterBlend = 0.095
    static let loadingTurn = 1.15
    static let playbackPulse = 0.96
    /// A step that has gone on this many seconds says what it is doing in the line under the bar.
    /// Quicker steps show only in the wings and the button.
    static let statusAfter: Double = 4
    /// Maximum silence between advances in a local reply, before the first complete call.
    static let localOutputDeadline: Duration = .seconds(20)
    // Listening. Wait for quiet before asking for a final transcript.
    static let correctionTimeout: Duration = .seconds(30)
    /// For Stop and the optional "Shorter pauses" setting.
    static let turnPause: Double = 0.8
    /// Recognition often supplies a period in the middle of a spoken request.
    static let conversationalPause: Double = 1.6
    // A short request or correction can end before the recognizer emits its first partial.
    static let shortTurnMinimumSpeech = 0.09
    static let answerPause = 1.2
    static let answerPauseWithoutWords = 1.5
    /// Wait longer when the recognizer is behind or the transcript ends in a comma or ellipsis.
    static let turnPauseUnfinished: Double = 2.8
    /// When the words so far have no full stop or question mark yet, this long.
    static let turnPauseUnpunctuated: Double = 2.1
    /// macOS's voice processing on the microphone: it takes what the Mac itself plays (music,
    /// spoken replies) out of what the microphone hears. Turned off for one Mac with
    /// `defaults write <bundle id> voiceEchoCancellation -bool false` if it ever misbehaves.
    static let echoCancellation = true
    /// When the mic can hear the Mac's audio, filter isolated words from playback.
    static let wordsWithoutEchoCancellation = 2
    /// How long to show guidance when the microphone cannot answer a review.
    static let answerHintSeconds: Double = 4
    /// "Stop" ends its turn once this many transcription passes in a row (about a second apart)
    /// have ended with it, even with no quiet spell after it.
    static let stopPassesToEndTurn = 2

    /// While the owner carries the bar the wings rise this far and hold, like a glide.
    static let carriedLift: CGFloat = 0.16

    // Notes and drawings on the screen (`Canvas`), the model's answers among them.
    /// The width a note is asked for at when nothing else says: an answer, and a model's note
    /// with no width of its own. It is narrower if its words need less.
    static let noteWidth: CGFloat = 340
    /// A note is as wide as its words need, between these.
    static let noteNarrowest: CGFloat = 80
    static let noteWidest: CGFloat = 460
    /// A note taller than this (or 60% of the screen) scrolls.
    static let noteTallest: CGFloat = 420
    /// The largest a chart or custom drawing is shown. Asked for larger, its content flows into
    /// this, with its words at their own size; shrinking it whole made them too small to read.
    static let drawingLargest = CGSize(width: 600, height: 480)
    /// Notes and drawings keep this far in from the screen's edges, so their X shows whole.
    static let noteMargin: CGFloat = 8

    // Control: how long the owner's own input holds the next action back, by kind, in seconds.
    // Each starts again with every event of its kind, and the task carries on by itself once
    // all are over.
    /// Moving the pointer only holds back actions that use the pointer (click, drag, scroll,
    /// the Dock): Wingsuit's event would land while the owner's hand is on the mouse.
    static let ownerPointerCooldown: Double = 0.4
    static let ownerScrollCooldown: Double = 0.8
    static let ownerClickCooldown: Double = 1.2
    static let ownerKeysCooldown: Double = 1.8

    /// The longest a model's wait may last, counted from when its picture was taken.
    static let waitLongest: Double = 5
    static let timedWaitLimit: Double = 30

    // Control: opening apps.
    /// A posted Dock click can start a cold process. Activation wakes this wait immediately.
    static let appFrontWait: Double = 10
    /// On first launch the app can activate before constructing its first window.
    static let appColdWindowWait: Double = 4
    /// Once it is in front, the longest it waits for one of its windows to show. Short: an app
    /// that opens with no window is in front all the same, and the next picture shows what came.
    static let appWindowWait: Double = 1.2
    /// How often those waits look again, besides the signals macOS sends.
    static let appWaitPoll: Double = 0.05
    /// After typing key by key into a field Wingsuit could not identify, how long the app gets
    /// to show the last keys before the field is read back.
    static let typedReadBackDelay: Double = 0.12
    /// Esc twice within this many seconds stops a task.
    static let escapeTwiceWithin: Double = 1

    // Pointing while speaking ("move this over there").
    /// The owner's pointer is sampled with each piece of microphone audio, no closer than this
    /// in audio seconds (about every 0.1 s at the microphone's usual buffer).
    static let pointerSampleSpacing: Double = 0.08
    /// Before the owner has said anything in a turn, only this many seconds of pointer are kept:
    /// enough for a "this" said as the turn's first word.
    static let pointerHistoryBeforeSpeech: Double = 2
    /// A pointer sample counts for a word only within this many seconds of when it was said.
    static let pointingReach: Double = 0.5
    /// A pointing word whose pointer is within this many points of an earlier one's did not
    /// point anywhere new, and gets no note of its own.
    static let pointingSameSpot: CGFloat = 12
    /// At most this many pointing notes go with one request or addition.
    static let pointingNotesMost = 3
    /// How long the app under the pointer has to answer each Accessibility question.
    static let pointingLookupTimeout: Float = 0.05

    // LM Studio, when Wingsuit starts it or loads a model in it (`LMStudio.ready`).
    /// How long LM Studio's own `lms server start` may take (LM Studio itself may have to open
    /// first), and then how long the server has to answer.
    static let lmStudioStartTimeout: Double = 30
    static let lmStudioAnswerWait: Double = 10
    /// How long to wait for LM Studio to load a model, in seconds.
    static let lmStudioLoadTimeout: Double = 300
    /// What a model Wingsuit loads gets: room for a screenshot and the task so far, one request at
    /// a time, and unloaded after five idle minutes to give the memory back. A model that is already
    /// loaded keeps the settings it has.
    static let lmStudioContextLength = 16384
    static let lmStudioParallel = 1
    static let lmStudioIdleUnload = 300
}
