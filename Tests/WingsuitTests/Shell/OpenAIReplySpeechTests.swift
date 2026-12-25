import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func realtimeVoiceOnlySharesSpeechAndRequiresCompletedAudio() throws {
        let line = "Take a left.\nRead the sign: \"Hello\"."
        let events = try OpenAIReplySpeech.events(text: line, voice: "cedar")
        #expect(events.count == 3)
        #expect(!events[0].contains("input_audio") && events[0].contains("cedar"))
        let event = try JSONSerialization.jsonObject(with: Data(events[1].utf8)) as? [String: Any]
        let item = event?["item"] as? [String: Any]
        let content = item?["content"] as? [[String: String]]
        #expect(content == [["type": "input_text", "text": line]])
        var decoder = OpenAIReplySpeech.Decoder()
        let end = Data(#"{"type":"response.done","response":{"status":"completed"}}"#.utf8)
        #expect(throws: VoiceService.Failure.response) { try decoder.accept(end) }
        let chunk = try decoder.accept(Data(#"{"type":"response.output_audio.delta","delta":"AAECBA=="}"#.utf8))
        #expect(chunk == Data([0, 1, 2, 4]) && !decoder.done)
        #expect(throws: VoiceService.Failure.response) {
            try decoder.accept(Data(#"{"type":"response.output_audio.delta","delta":"AA=="}"#.utf8))
        }
        _ = try decoder.accept(end)
        #expect(decoder.done)
        #expect(throws: VoiceService.Failure.response) { try decoder.accept(end) }
    }
}
