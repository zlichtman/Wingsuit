import FluidAudio
import Foundation
import Observation

/// Supertone's Supertonic 3 (OpenRAIL-M), converted by Fluid Inference.
/// All ten public presets share one pack. Only Download can fetch assets.
@Observable @MainActor
final class Supertonic3ReplySpeech {
    static let size = "About 190 MB"
    private static let folder = Repo.supertonic3.folderName
    private enum Failure: Error { case unavailable, unknownVoice, empty }
    typealias Fetch = @Sendable (URL, @escaping ProgressHandler) async throws -> URL

    private(set) var installed: Bool
    private(set) var downloading = false
    private(set) var progress: Double?
    private(set) var problem: String?
    private var streams = 0
    var canRemove: Bool { installed && !downloading && streams == 0 }
    private let root: URL
    let pack: URL
    private let fetch: Fetch
    private let trash: (URL) throws -> Void
    @ObservationIgnored private var transfer: Task<Void, Never>?
    @ObservationIgnored private var attempt: UUID?
    @ObservationIgnored private var manager: Loaded?

    /// Core ML can revisit model.mil to compile a new sequence shape later.
    /// Keep the private snapshot for the lifetime of the loaded manager.
    private final class Loaded: Sendable {
        let engine: Supertonic3Manager
        let root: URL

        init(engine: Supertonic3Manager, root: URL) {
            self.engine = engine
            self.root = root
        }

        deinit { try? FileManager.default.removeItem(at: root) }
    }

    init(trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
         directory: URL = URL.applicationSupportDirectory.appending(path: "Wingsuit/Supertonic3"),
         fetch: @escaping Fetch = { directory, progress in
             let pack = try await Supertonic3ResourceDownloader.ensureModels(
                 directory: directory, veVariant: nil, progressHandler: progress)
             try Task.checkCancellation()
             let names = Set(Supertonic3Voice.allCases.map(\.fileName))
             try await ModelHub.download(.supertonic3, subdirectory: "voice_styles", to: pack,
                                         shouldSkip: { !names.contains($0) })
             return pack
         }) {
        root = directory
        let location = directory.appending(path: Self.folder)
        pack = location
        self.fetch = fetch
        self.trash = trash
        installed = Self.complete(location)
    }

    private nonisolated static func complete(_ pack: URL) -> Bool {
        guard (try? pack.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return false }
        let files = ModelNames.Supertonic3.requiredModels.flatMap { ["\($0)/coremldata.bin", "\($0)/model.mil"] }
            + Array(ModelNames.Supertonic3.companionFiles) + Supertonic3Voice.allCases.map(\.fileName)
        return files.allSatisfy {
            guard let info = try? pack.appending(path: $0).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            else { return false }
            return info.isRegularFile == true && (info.fileSize ?? 0) > 0
        }
    }

    /// FluidAudio's initializer would download if a required path disappeared.
    /// Give it an isolated, complete set of files (copy-on-write on APFS) so
    /// removing the installed pack during load cannot start a network request.
    @concurrent private nonisolated static func load(_ pack: URL) async throws -> Loaded {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: "Wingsuit-Supertonic-" + UUID().uuidString)
        let local = root.appending(path: Repo.supertonic3.folderName)
        try files.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var keep = false
        defer { if !keep { try? files.removeItem(at: root) } }
        try files.createDirectory(at: local, withIntermediateDirectories: false)
        let required = ModelNames.Supertonic3.requiredFiles(veVariant: nil)
        for name in required {
            try Task.checkCancellation()
            let source = pack.appending(path: name)
            guard try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
                throw Failure.unavailable
            }
            try files.copyItem(at: source, to: local.appending(path: name))
        }
        guard required.allSatisfy({ files.fileExists(atPath: local.appending(path: $0).path) })
        else { throw Failure.unavailable }
        // The dynamic estimator changes sequence length for every phrase.
        // The accelerated backends can reject these shapes in FP16 mode.
        let engine = Supertonic3Manager(directory: root, computeUnits: .cpuOnly, vectorEstimator: .fp16Dynamic)
        try await engine.initialize()
        keep = true
        return Loaded(engine: engine, root: root)
    }

    func download() {
        guard !installed, !downloading else { return }
        let id = UUID()
        attempt = id
        problem = nil
        progress = nil
        downloading = true
        transfer = Task { [weak self] in
            guard let self, attempt == id else { return }
            defer { if attempt == id { finishTransfer() } }
            let files = FileManager.default
            let staging = root.appending(path: ".download-" + id.uuidString)
            do {
                try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                defer { try? files.removeItem(at: staging) }
                let folder = try await fetch(staging) { [weak self] update in
                    Task { @MainActor in
                        guard let self, self.attempt == id else { return }
                        self.progress = max(self.progress ?? 0, min(0.95, update.fractionCompleted * 0.95))
                    }
                }
                try Task.checkCancellation()
                guard attempt == id, Self.complete(folder) else { throw Failure.unavailable }
                // Check that the downloaded graphs actually load on this Mac
                // before making a partial pack visible to future launches.
                for voice in Supertonic3Voice.allCases {
                    _ = try Supertonic3VoiceStyle.load(from: folder.appending(path: voice.fileName))
                }
                _ = try await Self.load(folder)
                try Task.checkCancellation()
                guard attempt == id else { return }
                if files.fileExists(atPath: pack.path) {
                    _ = try files.replaceItemAt(pack, withItemAt: folder)
                } else {
                    try files.moveItem(at: folder, to: pack)
                }
                installed = Self.complete(pack)
                if !installed { throw Failure.unavailable }
            } catch {
                guard attempt == id, !Task.isCancelled else { return }
                problem = "Couldn’t install the Supertonic voices. Check your connection and free space, then try again."
            }
        }
    }

    private func finishTransfer() {
        transfer = nil
        attempt = nil
        downloading = false
        progress = nil
    }

    func cancelDownload() {
        transfer?.cancel()
        finishTransfer()
    }

    /// Never trash the parent directory or follow links to other models.
    /// Leave the installed state intact when Trash is unavailable.
    func remove() {
        guard canRemove else { return }
        do {
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false,
                  Self.complete(pack) else { throw Failure.unavailable }
            manager = nil
            try trash(pack)
            installed = false
            problem = nil
        } catch {
            problem = "Couldn’t move the Supertonic voices to Trash."
        }
    }

    func stream(_ text: String, voice: String, emit: @escaping @Sendable (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard let preset = Supertonic3Voice(rawValue: voice) else { throw Failure.unknownVoice }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw Failure.empty }
        streams += 1
        defer { streams -= 1 }
        problem = nil
        let style: Supertonic3VoiceStyle
        do {
            guard installed, Self.complete(pack) else { throw Failure.unavailable }
            style = try Supertonic3VoiceStyle.load(from: pack.appending(path: preset.fileName))
            if manager == nil { manager = try await Self.load(pack) }
        } catch {
            try Task.checkCancellation()
            manager = nil
            installed = false
            problem = "Couldn’t load the Supertonic voices. Download them again in Voice settings."
            throw error
        }
        guard let manager else { throw Failure.unavailable }
        try await Self.speak(text, style: style, manager: manager.engine, emit: emit)
    }

    @concurrent private nonisolated static func speak(_ text: String, style: Supertonic3VoiceStyle,
                                          manager: Supertonic3Manager,
                                          emit: @escaping @Sendable (Data) async throws -> Void) async throws {
        // Yield complete sentences promptly. FluidAudio handles smaller
        // sub-chunks within a sentence, including numbers and punctuation.
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { part, _, _, _ in
            guard let line = part?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { return }
            sentences.append(line)
        }
        if sentences.isEmpty { sentences = [text] }
        for (index, sentence) in sentences.enumerated() {
            try Task.checkCancellation()
            let output = try await manager.synthesize(text: sentence, language: "en", style: style, speed: 1)
            try Task.checkCancellation()
            let data = try pcm24(output.samples)
            guard !data.isEmpty else { throw Failure.empty }
            if index > 0 { try await emit(Data(repeating: 0, count: 2_400)) }
            // A single sentence can exceed the player's input limit.
            // Bound each handoff to one second, aligned to whole samples.
            for offset in stride(from: 0, to: data.count, by: 48_000) {
                try Task.checkCancellation()
                try await emit(data.dropFirst(offset).prefix(48_000))
            }
        }
    }

    nonisolated static func pcm24(_ samples: [Float]) throws -> Data {
        let converter = AudioConverter(sampleRate: 24_000)
        let floats = try converter.resample(samples, from: Double(Supertonic3Constants.sampleRate))
        return PocketReplySpeech.pcm16(floats)
    }
}
