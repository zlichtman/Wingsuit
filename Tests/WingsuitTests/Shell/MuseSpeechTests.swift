import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    private static func museFrame(_ type: String, _ content: [String: Any] = [:]) throws -> Data {
        var message = content
        message["type"] = type
        return try JSONSerialization.data(withJSONObject: ["event_id": "event", "type": type, "message": message])
    }

    @Test func museUsesItsOwnHandshakeAndWaitsForThePassage() throws {
        let hello = try MuseReplySpeech.handshake(voice: "velvet", key: "voice-only")
        let object = try #require(try JSONSerialization.jsonObject(with: Data(hello.utf8)) as? [String: Any])
        #expect(Set(object.keys) == ["authorization", "model", "session"])
        #expect(object["authorization"] as? [String: String] == ["access_token": "voice-only"])
        #expect(object["model"] as? String == "muse-realtime-voice-1.0")
        #expect(MuseReplySpeech.url.absoluteString == "wss://api.meta.ai/v1/voice/realtime")
        #expect(!hello.contains("delegation") && !hello.contains("input_audio_buffer"))
        #expect((try? MuseReplySpeech.handshake(voice: "jade", key: "abc\ndef")) == nil)
        #expect((try? MuseReplySpeech.handshake(voice: "unknown", key: "test")) == nil)

        var session = try MuseReplySpeech.Exchange(text: "A \"quote\"\nand a line.", voice: "velvet")
        let created = try Self.museFrame("session.created", ["session": ["audio": ["output": ["voice": "velvet"]]]])
        guard case let .send(instruction) = try session.accept(created) else {
            Issue.record("Missing passage")
            return
        }
        #expect(instruction.contains("conversation.item.create") && instruction.contains("developer"))
        #expect(instruction.contains("quote") && !instruction.contains("voice-only"))
        let added = try Self.museFrame("conversation.item.added")
        let done = try Self.museFrame("conversation.item.done")
        #expect(try session.accept(added) == .wait)
        guard case let .send(command) = try session.accept(done) else {
            Issue.record("No request for speech")
            return
        }
        #expect(command.contains("response.create") && !command.contains("quote"))
        let started = try Self.museFrame("response.created")
        #expect(try session.accept(started) == .wait)
        let audio = Data([0, 128, 0, 0, 255, 127])
        let chunk = try Self.museFrame("response.output_audio.delta", ["delta": audio.base64EncodedString()])
        #expect(try session.accept(chunk) == .audio(audio))
        let complete = try Self.museFrame("response.done", ["response": ["status": "completed"]])
        for status in ["incomplete", "cancelled", "failed"] {
            var failed = session
            let rejected = try Self.museFrame("response.done", ["response": ["status": status]])
            #expect(throws: VoiceService.Failure.self) { try failed.accept(rejected) }
        }
        #expect(try session.accept(complete) == .finished)
        #expect(throws: VoiceService.Failure.self) { try session.accept(chunk) }
    }

    @Test func museRejectsUnexpectedAudioAndUnconfirmedVoices() throws {
        var invalid = try MuseReplySpeech.Exchange(text: "Hello", voice: "jade")
        let auth = try Self.museFrame("error", ["error": ["type": "invalid_request_error", "param": "authorization.access_token"]])
        #expect(throws: VoiceService.Failure.authentication) { try invalid.accept(auth) }
        for frame in try [
            Self.museFrame("session.created", ["session": ["audio": ["output": ["voice": "jade"]]]]),
            Self.museFrame("conversation.item.done"),
            Self.museFrame("response.output_audio.delta", ["delta": "AA=="]),
            Self.museFrame("response.done", ["status": "completed"]),
            Self.museFrame("error", ["error": ["type": "invalid_request_error"]]),
            Self.museFrame("safety_violation"),
            Data(repeating: 0, count: 1_048_577)
        ] {
            var session = try MuseReplySpeech.Exchange(text: "Hello", voice: "velvet")
            #expect(throws: VoiceService.Failure.self) { try session.accept(frame) }
        }
    }
}
