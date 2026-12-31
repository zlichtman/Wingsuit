import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.VoiceChecks {
    @Test func onlyTheCurrentRecognitionFailureInterruptsWork() async {
        enum Failure: Error { case transcription }
        let voice = Voice()
        var failures = 0
        var delivered: [String] = []
        voice.onRecognitionFailure = { failures += 1 }
        let stopped = voice.finishPending({ throw Failure.transcription }) { text, _ in delivered.append(text) }
        voice.cancel()
        await stopped.value
        let silence = voice.finishPending({ ("", []) }) { text, _ in delivered.append(text) }
        await silence.value
        #expect(failures == 0)
        let failed = voice.finishPending({ throw Failure.transcription }) { text, _ in delivered.append(text) }
        await failed.value
        #expect(failures == 1 && !voice.midUtterance)
        let next = voice.finishPending({ ("Try again.", []) }) { text, _ in delivered.append(text) }
        await next.value
        #expect(delivered == ["Try again."])
    }

    @Test func aBreathDoesNotSubmitTheFirstHalfOfADictatedRequest() {
        var turn = Voice.TurnBuffer()
        func ready(_ text: String, after silence: Double, short: Bool = false, review: Bool = false) -> Bool {
            turn.readyToFinish(voiced: 1.1, silence: silence, partial: text, moreSpeech: false,
                               reviewing: review, canShortenPause: short)
        }
        #expect(!ready("Find my playlist.", after: 1.4))
        #expect(ready("Find my playlist.", after: Tuning.conversationalPause))
        #expect(!ready("Find my playlist", after: 1.8))
        #expect(!ready("Find my playlist…", after: 2.4))
        #expect(ready("Find my playlist.", after: Tuning.turnPause, short: true))
        #expect(ready("Stop.", after: Tuning.turnPause, review: true))
        #expect(!ready("Yes.", after: Tuning.turnPause, review: true))
        let held = turn.holdUnlessStop("Find my playlist.", pointing: [])
        #expect(held == nil)
        let combined = turn.consume("Use the live version.")
        #expect(combined == "Find my playlist. Use the live version.")
        #expect(turn.pending.isEmpty)
    }

    @Test func aRecognizerFailureKeepsTheDeviceAndBoundsAutomaticRetries() {
        var input = InputContinuity()
        let start = ContinuousClock.now
        func check(_ offset: Int, talking: Bool = false) -> InputContinuity.Recovery {
            let time = start + .seconds(offset)
            input.heard(seconds: 0.08, at: time)
            return input.recovery(at: time, speaking: talking)
        }
        #expect(check(0) == .none)
        input.streamEnded = true
        #expect(check(1, talking: true) == .none)
        #expect(check(2) == .renewRecognizer)
        #expect(check(3) == .none)
        input.streamEnded = true
        #expect(check(4) == .renewRecognizer)
        input.streamEnded = true
        #expect(check(5) == .reconnect)
        #expect(check(25) == .renewRecognizer)
        let lost = input.recovery(at: start + .seconds(29), speaking: true)
        #expect(lost == .reconnect)
    }

    @Test func shortSpeechFinishesWithoutAPartialTranscript() {
        var turn = Voice.TurnBuffer()
        func ready(_ voiced: Double, after silence: Double, review: Bool = false) -> Bool {
            turn.readyToFinish(voiced: voiced, silence: silence, partial: "", moreSpeech: true,
                               reviewing: review, canShortenPause: false)
        }
        #expect(!ready(0, after: 3))
        #expect(!ready(0.01, after: 3))
        #expect(!ready(0.2, after: Tuning.answerPauseWithoutWords))
        #expect(ready(0.2, after: Tuning.answerPauseWithoutWords, review: true))
        #expect(ready(0.2, after: Tuning.turnPauseUnfinished))
        #expect(!turn.readyToFinish(voiced: 1, silence: Tuning.turnPause, partial: "Yes.", moreSpeech: true,
                                    reviewing: true, canShortenPause: false))
        #expect(Voice.answerPause(after: "Yes,", moreSpeech: false) == nil)
        let source = OwnerWords.Source.spoken(echoCancelled: true)
        let task = OwnerWords.Moment(busy: true, taskRunning: true)
        for transcript in ["Okay, exit.", "Exit."] {
            let words = turn.consume(transcript)
            #expect(words == transcript)
            #expect(OwnerWords.reviewedRoute(words, from: source, at: .init(), heardDuring: nil, visible: nil) == .start)
            #expect(OwnerWords.reviewedRoute(words, from: source, at: task, heardDuring: nil, visible: nil) == .join)
        }
    }

    @Test func silenceIsDifferentFromInterruptedInput() {
        var input = InputContinuity()
        let now = ContinuousClock.now
        for n in 0..<120 {
            let time = now + .seconds(n)
            // No signal level required. Even a silent active tap supplies frames.
            input.heard(seconds: 0.02, at: time)
            #expect(!input.interrupted(at: time))
        }
        input.heard(seconds: 0, at: now + .seconds(122))
        #expect(!input.interrupted(at: now + .seconds(122)))
        #expect(input.interrupted(at: now + .seconds(123)))
        input.heard(seconds: 0.02, at: now + .seconds(124))
        input.streamEnded = true
        #expect(input.interrupted(at: now + .seconds(124)))
    }

    @Test func replyNeverReopensAStoppedMic() {
        var session = ListeningSession()
        let disabled = session.pausedForReply(wasListening: false)
        #expect(Bool(!session.takeResume(disabled, visible: true, quitting: false)))
        let stopped = session.pausedForReply(wasListening: true)
        session.end()
        #expect(Bool(!session.takeResume(stopped, visible: true, quitting: false)))
        let old = session.pausedForReply(wasListening: true)
        let next = session.pausedForReply(wasListening: true)
        #expect(Bool(!session.takeResume(old, visible: true, quitting: false)))
        #expect(Bool(session.takeResume(next, visible: true, quitting: false)))
        #expect(Bool(!session.takeResume(next, visible: true, quitting: false)))
        let hidden = session.pausedForReply(wasListening: true)
        #expect(Bool(!session.takeResume(hidden, visible: false, quitting: false)))
        let quit = session.pausedForReply(wasListening: true)
        #expect(Bool(!session.takeResume(quit, visible: true, quitting: true)))
    }

    @Test func recoverOnlyOnceDuringRepeatedAudioInterruptions() {
        var session = ListeningSession()
        let now = ContinuousClock.now
        #expect(Bool(!session.shouldReconnect(at: now, active: false)))
        #expect(Bool(session.shouldReconnect(at: now, active: true)))
        #expect(Bool(!session.shouldReconnect(at: now + .seconds(4), active: true)))
        #expect(Bool(session.shouldReconnect(at: now + .seconds(30), active: true)))
    }
}
