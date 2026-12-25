import AppKit
import SwiftUI
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func sharedReplySpeedIsAppliedOncePerProvider() {
        #expect(ReplyProvider.allCases.filter { !$0.usesService } == [.kokoro, .pocket, .supertonic])
        for provider in ReplyProvider.allCases {
            for rate in [0.7, 1, 1.2, 1.4] {
                let speed = ReplySpeed(rate, for: provider)
                #expect(speed.synthesis * speed.playback == rate)
                if provider == .kokoro {
                    #expect(speed.playback == 1)
                } else {
                    #expect(speed.synthesis == 1)
                }
            }
        }
        #expect(ReplySpeed.normalized(.nan) == 1)
        #expect(ReplySpeed.normalized(1.3999999) == 1.4)
    }

    @Test func browsingAPIVoicesDoesNotRouteRepliesBeforeUse() throws {
        let suite = "Wingsuit.Speech.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let speaker = SpokenReplies(defaults: defaults)
        speaker.rate = 1.2
        for provider in ReplyProvider.allCases where provider.usesService {
            #expect(speaker.profile(provider).provider == provider)
        }
        #expect(!speaker.apply(speaker.profile(.custom), key: ""))
        #expect(speaker.apply(speaker.profile(.muse), key: ""))
        #expect(speaker.provider == .muse && speaker.speed.playback == 1.2)
        #expect(!speaker.enabled && !speaker.speaking)
    }

    @Test func retiredVoiceStaysLocalUntilMuseIsChosen() throws {
        let suite = "Wingsuit.Speech.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        defaults.set("mistral", forKey: "spokenReplies.provider")
        defaults.set("gb_jane_neutral", forKey: "speech.mistral.voice")
        let speaker = SpokenReplies(defaults: defaults)
        #expect(!speaker.service.provider.usesService)
        var draft = speaker.profile(.muse)
        #expect(draft.voice == "jade")
        #expect(MuseReplySpeech.voices.contains(draft.voice))
        draft.voice = try #require(MuseReplySpeech.voices.first(where: { $0 != "jade" }))
        #expect(speaker.apply(draft, key: ""))
        let restored = SpokenReplies(defaults: defaults)
        #expect(restored.provider == .muse && restored.service == draft)
        #expect(defaults.string(forKey: "speech.mistral.voice") == "gb_jane_neutral")
    }

    @Test func pocketRemovalOnlyMovesTheManagedPackAndAllowsRestore() async throws {
        let suite = "Wingsuit.Pocket.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let root = Project.scratch("pocket-removal")
        let files = FileManager.default
        defer { try? files.removeItem(at: root) }
        let pack = try makePocketFixture(in: root)
        let untouched = root.appending(path: "unrelated")
        try Data([9]).write(to: untouched)
        let moved = root.appending(path: "FakeTrash")
        let rejected = PocketReplySpeech(trash: { _ in throw CocoaError(.fileWriteNoPermission) }, directory: root)
        rejected.remove()
        #expect(rejected.installed && rejected.problem != nil)
        let pocket = PocketReplySpeech(trash: { url in
            #expect(url == pack)
            try files.moveItem(at: url, to: moved)
        }, directory: root) { _, _ in throw CancellationError() }
        defaults.set(ReplyProvider.pocket.rawValue, forKey: "spokenReplies.provider")
        let speaker = SpokenReplies(defaults: defaults, pocket: pocket)
        #expect(speaker.provider == .pocket && pocket.canRemove)
        await speaker.removeVoices(.pocket)
        #expect(!pocket.installed && !pocket.downloading)
        #expect(speaker.previouslyRemoved(.pocket) && files.fileExists(atPath: moved.path))
        #expect(!files.fileExists(atPath: pack.path))
        #expect(try Data(contentsOf: untouched) == Data([9]))
        pocket.download()
        #expect(pocket.downloading)
        pocket.cancelDownload()
        try files.moveItem(at: moved, to: pack)
        #expect(PocketReplySpeech(directory: root).installed)
        let linked = root.appending(path: "alias")
        try files.createSymbolicLink(at: linked, withDestinationURL: root)
        let alias = PocketReplySpeech(trash: { _ in Issue.record("Must refuse symbolic links") }, directory: linked)
        alias.remove()
        #expect(files.fileExists(atPath: pack.path))
    }

    /// Only sentinel files. No model, network, system voices, Keychain or audio.
    private func makePocketFixture(in root: URL) throws -> URL {
        let pack = PocketReplySpeech(directory: root).pack
        for path in ["arch.json", "pocket_state.json", "constants_bin/bos_emb.bin",
                     "constants_bin/tokenizer.model", "constants_bin/text_embed_table.bin",
                     "pocket_state.mlmodelc/coremldata.bin", "pocket_state.mlmodelc/model.mil",
                     "mimi_decoder.mlmodelc/coremldata.bin", "mimi_decoder.mlmodelc/model.mil",
                     "constants_bin/alba.safetensors", "constants_bin/javert.safetensors"] {
            let file = pack.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([1]).write(to: file)
        }
        return pack
    }

}
