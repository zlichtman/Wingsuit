import AVFoundation
import Testing
@testable import Wingsuit

/// Fixtures only. No credentials are looked up and no request is started.
extension AllChecks.ShellChecks {
    @Test func speechRequestsSeparateKeysAndSendOnlyThePlaybackText() throws {
        let muse = VoiceService(.muse)
        #expect(try muse.account() == "muse")
        #expect((try? muse.request("Ready.", key: "fixture")) == nil)
        var eleven = VoiceService(.elevenLabs)
        let voice = try eleven.request("Ready.", key: "fixture")
        #expect(voice.url?.query == "output_format=pcm_24000")
        #expect(voice.value(forHTTPHeaderField: "xi-api-key") == "fixture")
        #expect(voice.value(forHTTPHeaderField: "Authorization") == nil)
        let elevenBody = try JSONSerialization.jsonObject(with: voice.httpBody ?? Data()) as? [String: String]
        #expect(elevenBody == ["model_id": "eleven_multilingual_v2", "text": "Ready."])
        let accounts = try [muse.account(), eleven.account(), VoiceService(.openAI).account()]
        #expect(Set(accounts).count == 3)
        #expect((try? eleven.request("", key: "fixture")) == nil)
        #expect((try? eleven.request("Ready.", key: "wrong\nheader")) == nil)
        eleven.voice = "../other"
        #expect((try? eleven.request("Ready.", key: "fixture")) == nil)
    }

    @Test func speechEndpointRejectsRedirectsAndScopesCustomKeys() throws {
        var service = VoiceService(.custom)
        service.model = "sample"
        service.voice = "test"
        service.endpoint = "http://127.0.0.1:9000/v1/audio/speech"
        let local = try service.account()
        let request = try service.request("Test", key: "")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        service.endpoint = "https://example.org/v1/audio/speech"
        let remote = try service.account()
        #expect(remote != local)
        service.endpoint = "https://example.org:8443/v1/audio/speech"
        let changed = try service.account()
        #expect(changed != remote)
        for endpoint in ["http://example.org/v1/audio/speech", "http://localhost.example.org/v1/audio/speech",
                         "https://key@host/v1/audio/speech", "https://example.org/v1/audio/speech?key=secret",
                         "file:///v1/audio/speech", "https://example.org/v1/chat/completions"] {
            service.endpoint = endpoint
            #expect((try? service.request("Test", key: "fixture")) == nil)
        }
        let url = try #require(request.url)
        for (code, type) in [(302, "audio/pcm"), (200, "application/json"), (200, "text/html"), (403, "audio/pcm")] {
            let response = try #require(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
                                                       headerFields: ["Content-Type": type]))
            #expect(throws: VoiceService.Failure.self) { try service.validate(response) }
        }
    }

    @Test func voicePacketsAreBoundedAndDecodedInOrder() throws {
        func decode(_ bytes: Data) throws -> Data {
            var decoder = VoiceService.Decoder()
            var result = Data()
            for byte in bytes {
                if let pcm = try decoder.append(byte) { result.append(pcm) }
            }
            if let pcm = try decoder.finish() { result.append(pcm) }
            return result
        }
        let raw = Data([0x00, 0x80, 0x00, 0x00, 0xff, 0x7f])
        let stream = Data(repeating: 6, count: 24_002)
        let plain = try decode(stream)
        #expect(plain == stream)
        #expect((try? decode(Data("RIFF".utf8))) == nil)
        #expect((try? decode(Data([0]))) == nil)
        let buffer = try SpokenReplies.pcm(raw)
        let samples = try #require(buffer.floatChannelData?[0])
        #expect(buffer.frameLength == 3 && buffer.format.sampleRate == 24_000)
        #expect(samples[0] == -1 && samples[1] == 0 && samples[2] > 0.99 && samples[2] < 1)
    }

    @Test func choosingPocketOrACloudVoiceDoesNotStartPlayback() throws {
        let suite = "Wingsuit.SpeechChoice.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let pocket = PocketReplySpeech(directory: URL.temporaryDirectory.appending(path: suite)) { _, _ in
            Issue.record("Selecting a speech engine must never start a download.")
            throw CancellationError()
        }
        let speaker = SpokenReplies(defaults: defaults, pocket: pocket)
        #expect(!speaker.provider.usesService && !speaker.enabled)
        speaker.provider = .pocket
        speaker.pocketVoice = .javert
        let saved = SpokenReplies(defaults: defaults, pocket: pocket)
        #expect(saved.provider == .pocket && saved.pocketVoice == .javert)
        for provider in ReplyProvider.allCases {
            speaker.provider = provider
            #expect(!speaker.speaking && !speaker.playing && !speaker.pocket.downloading)
        }
    }
}
