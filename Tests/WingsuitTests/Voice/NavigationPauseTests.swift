import Testing
@testable import Wingsuit

extension AllChecks.VoiceChecks {
    @Test func shorterPauseRequiresStableSpeech() {
        var turn = Voice.TurnBuffer()
        for words in ["New tab", "Lance Musique"] {
            #expect(turn.pause(after: words, speechSinceUpdate: false, canShortenPause: true) == Tuning.turnPause)
            #expect(turn.pause(after: words, speechSinceUpdate: true, canShortenPause: true) == Voice.pause(after: words))
            #expect(turn.pause(after: words, speechSinceUpdate: false, canShortenPause: false) == Voice.pause(after: words))
        }
        for words in ["", "Tell me…", "Wait,"] {
            #expect(turn.pause(after: words, speechSinceUpdate: false, canShortenPause: true) == Tuning.turnPauseUnfinished)
        }
        #expect(turn.consume("Tell me how to…").isEmpty)
        #expect(turn.pause(after: "scroll down", speechSinceUpdate: false, canShortenPause: true) == Tuning.turnPauseUnpunctuated)
        let joined = turn.consume("scroll down")
        #expect(joined == "Tell me how to scroll down")
    }

    @Test func navigationPauseDoesNotCommitAPartialTranscript() {
        var turn = Voice.TurnBuffer()
        #expect(turn.pause(after: "next tab", speechSinceUpdate: false, canShortenPause: true) == Tuning.turnPause)
        let revised = turn.consume("Don't go to the next tab.")
        #expect(revised == "Don't go to the next tab.")
        let source = OwnerWords.Source.spoken(echoCancelled: true)
        let answer = OwnerWords.route("Next tab", from: source, at: .init(busy: true, taskRunning: true, questionPending: true))
        #expect(answer == .answer)
        let approval = OwnerWords.route("Next tab", from: source, at: .init(busy: true, taskRunning: true, approvalPending: true))
        #expect(approval != .approve && approval != .start)
    }
}
