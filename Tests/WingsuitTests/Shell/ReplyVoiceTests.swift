import AVFoundation
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ShellChecks {
    /// No microphone, terminal, or network. Feed short answers at normal speed
    /// through the real recognizer, turn boundary and visible approval routing.
    @Test func voicePreferencesAndCancellation() throws {
        let suite = "Wingsuit.SpeechFixture.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        defaults.set(1.1000000001, forKey: "spokenReplies.rate")
        let speaker = SpokenReplies(defaults: defaults)
        #expect(speaker.rate == 1.1)
        #expect(!speaker.enabled)
        speaker.provider = .kokoro
        speaker.voice = .michael
        speaker.rate = 0.9
        speaker.enabled = true
        speaker.speak("Stop before output starts.")
        #expect(speaker.speaking)
        speaker.listening = true
        #expect(!speaker.speaking)
        speaker.speak("Must stay silent.")
        #expect(!speaker.speaking)
        let saved = SpokenReplies(defaults: defaults)
        #expect(saved.provider == .kokoro && saved.voice == .michael && saved.rate == 0.9 && saved.enabled)
    }

    @Test func speechPreparesReadablePhrasesWithoutLosingWords() {
        let text = ReplySpeechText.prose("## **Plans**\n- Read [the guide](https://example.com/a)\n- Meet at 2.30 pm.")
        #expect(text == "Plans. Read the guide. Meet at 2.30 pm.")
        let parts = ReplySpeechText.passages(text, limit: 22)
        #expect(parts == ["Plans. Read the guide.", "Meet at 2.30 pm."])
        let longWord = String(repeating: "a", count: 500)
        #expect(ReplySpeechText.passages(longWord + " next") == [longWord, "next"])
        let noAudio = SpokenReplies.kokoroProblem(ReplySynthesizer.Problem.noAudio)
        let missing = SpokenReplies.kokoroProblem(ReplySynthesizer.Problem.missingFiles)
        #expect(noAudio != missing && !noAudio.contains("Reinstall"))
    }

    @Test func dockStopRemainsAvailableAfterTheTaskEnds() {
        #expect(!AppDelegate.showsDockStop(working: false, speaking: false, listening: false))
        #expect(AppDelegate.showsDockStop(working: true, speaking: false, listening: false))
        #expect(AppDelegate.showsDockStop(working: false, speaking: true, listening: false))
        #expect(AppDelegate.showsDockStop(working: false, speaking: false, listening: true))
    }

}
