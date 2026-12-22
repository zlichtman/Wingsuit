import FluidAudio
import Foundation
import Observation

/// English presets from Kyutai Pocket TTS, converted by Fluid Inference.
/// Settings is the only caller allowed to start a download. Playback uses
/// load(from:) instead of initialize(), which may fetch missing assets.
@Observable @MainActor
final class PocketReplySpeech {
    static let size = "About 145 MB"
    private static let model = PocketTtsSmallModel.english18m
    private static let voices: Set<String> = ["alba", "javert"]
    private static let privateLogs: Void = {
        // The SDK's info-level messages include each spoken phrase.
        AppLogger.minimumLevel = max(AppLogger.minimumLevel, .error)
        AppLogger.mirrorsToConsole = false
    }()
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
    @ObservationIgnored private var manager: PocketTtsSmallManager?

    init(trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) },
         directory: URL = URL.applicationSupportDirectory.appending(path: "Wingsuit/PocketTTS"),
         fetch: @escaping Fetch = { directory, progress in
             try await PocketTtsSmallDownloader.ensurePack(.english18m, directory: directory, progressHandler: progress)
         }) {
        let pack = directory.appending(path: Self.model.rawValue)
        self.root = directory
        self.pack = pack
        self.fetch = fetch
        self.trash = trash
        installed = Self.complete(pack)
    }

    /// A directory can appear before its first file arrives. Check both
    /// presets and the same model / constant sentinels as the SDK.
    private static func complete(_ pack: URL) -> Bool {
        let files = ["arch.json", "pocket_state.json", "constants_bin/bos_emb.bin",
                     "constants_bin/tokenizer.model", "constants_bin/text_embed_table.bin",
                     "pocket_state.mlmodelc/coremldata.bin", "pocket_state.mlmodelc/model.mil",
                     "mimi_decoder.mlmodelc/coremldata.bin", "mimi_decoder.mlmodelc/model.mil"]
            + voices.map { "constants_bin/\($0).safetensors" }
        guard (try? pack.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { return false }
        return files.allSatisfy {
            guard let info = try? pack.appending(path: $0).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            else { return false }
            return info.isRegularFile == true && (info.fileSize ?? 0) > 0
        }
    }

    private static func load(_ pack: URL) async throws -> PocketTtsSmallManager {
        _ = privateLogs
        let engine = PocketTtsSmallManager(model: model)
        try await engine.load(from: pack)
        let available = try await engine.availableVoices()
        guard await engine.arch?.sampleRate == 24_000,
              voices.isSubset(of: available) else { throw Failure.unavailable }
        return engine
    }

    func download() {
        guard !installed, !downloading else { return }
        _ = Self.privateLogs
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
                        self.progress = max(self.progress ?? 0, min(1, update.fractionCompleted))
                    }
                }
                try Task.checkCancellation()
                guard attempt == id, Self.complete(folder) else { throw Failure.unavailable }
                // Check that the downloaded graphs actually load on this Mac
                // before making a partial pack visible to future launches.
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
                problem = "Couldn’t install the Pocket voices. Check your connection and free space, then try again."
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
            problem = "Couldn’t move the Pocket voices to Trash."
        }
    }

    func stream(_ text: String, voice: String, emit: @escaping @Sendable (Data) async throws -> Void) async throws {
        try Task.checkCancellation()
        guard Self.voices.contains(voice) else { throw Failure.unknownVoice }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.empty }
        streams += 1
        defer { streams -= 1 }
        problem = nil
        let session: PocketTtsSmallSession
        do {
            guard installed, Self.complete(pack) else { throw Failure.unavailable }
            if manager == nil { manager = try await Self.load(pack) }
            try Task.checkCancellation()
            guard let manager else { throw Failure.unavailable }
            session = try await manager.makeSession(voice: voice)
        } catch {
            try Task.checkCancellation()
            manager = nil
            installed = false
            problem = "Couldn’t load the Pocket voices. Download them again in Voice settings."
            throw error
        }
        try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                session.enqueue(text)
                session.finish()
                var produced = false
                for try await frame in session.frames where !frame.samples.isEmpty {
                    try Task.checkCancellation()
                    try await emit(Self.pcm16(frame.samples))
                    produced = true
                }
                try Task.checkCancellation()
                if !produced { throw Failure.empty }
            } catch {
                await session.cancel()
                throw error
            }
        } onCancel: {
            Task { await session.cancel() }
        }
    }

    /// Signed little-endian 24 kHz mono, matching the shared reply player.
    nonisolated static func pcm16(_ samples: [Float]) -> Data {
        let words = samples.map { sample -> Int16 in
            guard sample.isFinite else { return 0 }
            let scaled = (min(1, max(-1, sample)) * 32768).rounded()
            return Int16(clamping: Int(scaled)).littleEndian
        }
        return words.withUnsafeBytes { Data($0) }
    }
}
