import Foundation

/// One ephemeral, text-in/audio-out session for a reply passage. No microphone,
/// conversation history, screen data, action tools or persistent server state.
enum OpenAIReplySpeech {
    typealias Failure = VoiceService.Failure
    static let model = "gpt-realtime-2.1-mini"

    static func events(text: String, voice: String) throws -> [String] {
        let selected: Any = voice.hasPrefix("voice_") ? ["id": voice] as Any : voice
        let output: [String: Any] = ["format": ["type": "audio/pcm", "rate": 24_000], "voice": selected]
        let session: [String: Any] = [
            "type": "realtime", "output_modalities": ["audio"], "audio": ["output": output],
            "instructions": ReplySocket.readAloud
        ]
        let item: [String: Any] = ["type": "message", "role": "user",
                                  "content": [["type": "input_text", "text": text]]]
        let payloads: [[String: Any]] = [
            ["type": "session.update", "session": session],
            ["type": "conversation.item.create", "item": item],
            ["type": "response.create", "response": ["output_modalities": ["audio"]]]
        ]
        return try payloads.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
    }

    struct Decoder {
        private(set) var done = false
        private var count = 0
        mutating func accept(_ data: Data) throws -> Data? {
            guard !done, data.count <= 1_048_576,
                  let message = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let kind = message["type"] as? String else { throw Failure.response }
            switch kind {
            case "response.output_audio.delta":
                guard let encoded = message["delta"] as? String, let audio = Data(base64Encoded: encoded),
                      !audio.isEmpty, audio.count.isMultiple(of: 2) else { throw Failure.response }
                count += audio.count
                guard count <= 48_000 * 180 else { throw Failure.limit }
                return audio
            case "response.done":
                guard count > 0, let response = message["response"] as? [String: Any],
                      response["status"] as? String == "completed" else { throw Failure.response }
                done = true
            case "error":
                let detail = message["error"] as? [String: Any]
                switch detail?["code"] as? String {
                case "invalid_api_key", "invalid_authentication": throw Failure.authentication
                case "rate_limit_exceeded", "insufficient_quota": throw Failure.limit
                default: throw Failure.response
                }
            default: break
            }
            return nil
        }
    }

    static func stream(text: String, voice: String, key: String, emit: @escaping @Sendable (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard VoiceService.validKey(key), !voice.isEmpty, !text.isEmpty,
              let url = URL(string: "wss://api.openai.com/v1/realtime?model=" + model) else { throw Failure.settings }
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        try await ReplySocket.connect(request) { task in
            for event in try events(text: text, voice: voice) {
                try Task.checkCancellation()
                try await task.send(.string(event))
            }
            var decoder = Decoder()
            while !decoder.done {
                if let audio = try decoder.accept(await ReplySocket.read(task)) {
                    try await ReplySocket.play(audio, emit: emit)
                }
            }
        }
    }
}
