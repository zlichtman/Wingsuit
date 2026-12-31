import Foundation

/// A speech-only destination. Each provider has its own voice settings and Keychain
/// account. The custom server has a separate account for each exact URL.
struct VoiceService: Equatable, Sendable {
    enum Failure: Error, Equatable {
        case settings, authentication, limit, response

        var message: String {
            switch self {
            case .settings: "Check the voice, model and speech endpoint in Voice settings."
            case .authentication: "Check the API key for this voice in Voice settings."
            case .limit: "The speech service reached a limit. Check your plan or try again later."
            case .response: "Speech didn’t finish. Check the service, voice ID and audio format."
            }
        }
    }

    let provider: ReplyProvider
    var voice: String
    var model: String
    var endpoint: String

    private static func prefix(_ provider: ReplyProvider) -> String { "speech." + provider.rawValue + "." }

    init(_ provider: ReplyProvider, defaults: UserDefaults? = nil) {
        self.provider = provider
        let prefix = Self.prefix(provider)
        let saved = defaults?.string(forKey: prefix + "voice")
        endpoint = ""
        switch provider {
        case .muse:
            model = MuseReplySpeech.model
            voice = saved ?? "jade"
        case .elevenLabs:
            model = defaults?.string(forKey: prefix + "model") ?? "eleven_multilingual_v2"
            voice = saved ?? "JBFqnCBsd6RMkjVDRZzb"
        case .openAI:
            model = OpenAIReplySpeech.model
            voice = saved ?? "marin"
        case .custom:
            model = defaults?.string(forKey: prefix + "model") ?? ""
            voice = saved ?? ""
            endpoint = defaults?.string(forKey: prefix + "url") ?? ""
        case .kokoro, .pocket, .supertonic:
            model = ""
            voice = ""
        }
    }

    func save(in defaults: UserDefaults) throws {
        _ = try account()
        let prefix = Self.prefix(provider)
        defaults.set(voice, forKey: prefix + "voice")
        defaults.set(model, forKey: prefix + "model")
        if provider == .custom { defaults.set(endpoint, forKey: prefix + "url") }
    }

    func account() throws -> String {
        guard provider.usesService, !model.isEmpty, !voice.isEmpty,
              [voice, model].allSatisfy({ $0.utf8.count <= 180 && $0.utf8.allSatisfy { (33...126).contains($0) } }),
              provider != .muse || (model == MuseReplySpeech.model && MuseReplySpeech.voices.contains(voice)),
              provider != .elevenLabs || voice.allSatisfy({ $0.isLetter || $0.isNumber || "-_".contains($0) })
        else { throw Failure.settings }
        if provider == .custom { return try "custom." + customURL().absoluteString }
        return provider.rawValue
    }

    private func customURL() throws -> URL {
        guard endpoint.utf8.count <= 512, !endpoint.contains("%"),
              let url = URL(string: endpoint, encodingInvalidCharacters: false),
              let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.port.map({ (1...65535).contains($0) }) ?? true,
              url.path == "/v1/audio/speech",
              scheme == "https" || (scheme == "http" && ["127.0.0.1", "[::1]", "::1", "localhost"].contains(host))
        else { throw Failure.settings }
        return url
    }

    static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= 2048 && key.utf8.allSatisfy { (33...126).contains($0) }
    }

    /// No microphone data, screenshots, chat turns or instructions are accepted here.
    func request(_ text: String, key: String) throws -> URLRequest {
        _ = try account()
        guard !text.isEmpty, text.count <= 1200 else { throw Failure.settings }
        guard Self.validKey(key) || (key.isEmpty && provider == .custom) else { throw Failure.authentication }
        let url: URL
        let body: [String: Any]
        switch provider {
        case .elevenLabs:
            url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voice)/stream?output_format=pcm_24000")!
            body = ["model_id": model, "text": text]
        case .custom:
            url = try customURL()
            body = ["model": model, "voice": voice, "input": text, "response_format": "pcm"]
        default: throw Failure.settings
        }
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            if provider == .elevenLabs { request.setValue(key, forHTTPHeaderField: "xi-api-key") }
            else { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// All adapters emit mono PCM16 little-endian at 24 kHz. Awaiting the consumer
    /// bounds the amount of generated speech queued ahead of the listener.
    func stream(_ text: String, emit: @escaping @Sendable (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard !text.isEmpty, text.utf8.count <= 24_000 else { throw Failure.limit }
        let passages = ReplySpeechText.passages(text, limit: 480)
        guard passages.count <= 32, passages.allSatisfy({ $0.count <= 1200 }) else { throw Failure.limit }
        let key = try KeyStore.speechKey(account: account()) ?? ""
        try Task.checkCancellation()
        guard Self.validKey(key) || (key.isEmpty && provider == .custom) else { throw Failure.authentication }
        for passage in passages {
            try Task.checkCancellation()
            if provider == .muse {
                try await MuseReplySpeech.stream(text: passage, voice: voice, key: key, emit: emit)
            } else if provider == .openAI {
                try await OpenAIReplySpeech.stream(text: passage, voice: voice, key: key, emit: emit)
            } else {
                try await receive(request(passage, key: key), emit: emit)
            }
        }
    }

    func validate(_ response: HTTPURLResponse) throws {
        switch response.statusCode {
        case 401, 403: throw Failure.authentication
        case 402, 429: throw Failure.limit
        case 200..<300: break
        default: throw Failure.response
        }
        let type = response.mimeType?.lowercased() ?? ""
        if !["audio/pcm", "audio/x-pcm", "audio/raw", "application/octet-stream"].contains(type) {
            throw Failure.response
        }
    }

    private func receive(_ request: URLRequest, emit: @escaping @Sendable (Data) async throws -> Void) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 180
        let session = URLSession(configuration: configuration, delegate: ModelClient.NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        try await withTaskCancellationHandler {
            let (bytes, response) = try await session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else { throw Failure.response }
            try validate(response)
            var decoder = Decoder()
            for try await byte in bytes {
                if let audio = try decoder.append(byte) {
                    try Task.checkCancellation()
                    try await emit(audio)
                }
            }
            if let last = try decoder.finish() { try await emit(last) }
        } onCancel: { session.invalidateAndCancel() }
    }

    /// Bound raw PCM and reject empty, truncated or encoded audio.
    struct Decoder {
        private var data = Data()
        private var bytes = 0
        private var heard = false

        mutating func append(_ byte: UInt8) throws -> Data? {
            bytes += 1
            guard bytes <= 12_000_000 else { throw Failure.response }
            data.append(byte)
            return data.count == 12_000 ? try take() : nil
        }

        mutating func finish() throws -> Data? {
            if !data.isEmpty { return try take() }
            guard heard else { throw Failure.response }
            return nil
        }

        private mutating func take() throws -> Data {
            guard data.count.isMultiple(of: 2),
                  heard || (!data.starts(with: "RIFF".utf8) && !data.starts(with: "ID3".utf8)) else {
                throw Failure.response
            }
            heard = true
            defer { data = Data() }
            return data
        }
    }
}
