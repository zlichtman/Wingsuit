import AppKit
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks {
    /// Spoken turns, and a recording through the microphone's own transcription.
    @Suite @MainActor struct VoiceChecks {
        init() { _ = NSApplication.shared }

        /// Turn-taking, then what spoken words mean (SpokenTurn) and where they go (OwnerWords).
        @Test func turns() { Voice.checkTurns() }

        @Test func transcribeKitModelPinsAndSavedChoices() throws {
            let suite = "Wingsuit.VoiceFixture.\(UUID().uuidString)"
            let defaults = try #require(FixtureDefaults.suite(suite))
            defer { FixtureDefaults.remove(defaults, suite: suite) }
            #expect(Voice.savedModel(in: defaults) == .nano)
            defaults.set("2b-8bit-ne", forKey: "voiceModel")
            #expect(Voice.savedModel(in: defaults) == .large)
            defaults.set("nano-8bit", forKey: "voiceModel")
            #expect(Voice.savedModel(in: defaults) == .nano)
            defaults.set("unknown", forKey: "voiceModel")
            #expect(Voice.savedModel(in: defaults) == .nano)

            let store = Voice.store
            #expect(store.repository == "Pentode/cohere-transcribe-2.0-coreml")
            #expect(store.revision == "5dd4f0c51c7065d1be88742ce8776a73fcba7749")
            #expect(Set(store.manifestSHA256.keys) == Set(Voice.Model.allCases.map(\.rawValue)))
            #expect(Set(store.manifestSHA256.values).count == Voice.Model.allCases.count)
            for hash in store.manifestSHA256.values {
                #expect(hash.count == 64 && hash.allSatisfy(\.isHexDigit))
            }
        }
    }
}
