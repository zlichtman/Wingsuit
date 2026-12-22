import CryptoKit
import Foundation
import KokoroCoreML
import Observation

/// Downloadable resources live outside the signature so the owner can remove them.
@Observable @MainActor final class KokoroPack {
    nonisolated static let defaultDirectory = URL.applicationSupportDirectory
        .appending(path: "Wingsuit/Kokoro", directoryHint: .isDirectory)
    static let size = "About 100 MB"
    let directory: URL
    private(set) var installed: Bool
    private(set) var downloading = false
    private(set) var problem: String?
    var progress: Double? { nil }
    var canRemove: Bool { installed && !downloading && Self.valid(directory) }
    @ObservationIgnored private var transfer: Task<Void, Never>?

    init(directory: URL = KokoroPack.defaultDirectory) {
        self.directory = directory
        installed = Self.valid(directory)
    }

    private nonisolated static func safeFolder(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false
    }

    nonisolated static func valid(_ folder: URL) -> Bool {
        let files = ["kokoro_frontend.mlmodelc/weights/weight.bin", "kokoro_backend.mlmodelc/weights/weight.bin",
                     "voices/af_heart.bin", "voices/am_michael.bin"]
        return safeFolder(folder.deletingLastPathComponent()) && safeFolder(folder)
            && KokoroEngine.isDownloaded(at: folder)
            && files.allSatisfy { name in
                let url = folder.appending(path: name)
                guard let info = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]) else { return false }
                return info.isRegularFile == true && (info.fileSize ?? 0) > 0
            }
    }

    func download() {
        guard !installed, transfer == nil else { return }
        problem = nil
        downloading = true
        transfer = Task {
            defer { downloading = false; transfer = nil }
            do {
                let url = URL(string: "https://github.com/Jud/kokoro-coreml/releases/download/models-2026-03-23/kokoro-models.tar.gz")!
                let (archive, response) = try await URLSession.shared.download(from: url)
                defer { try? FileManager.default.removeItem(at: archive) }
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                try Task.checkCancellation()
                let stage = try await Self.unpack(archive, beside: directory)
                defer { try? FileManager.default.removeItem(at: stage) }
                try Task.checkCancellation()
                try FileManager.default.moveItem(at: stage, to: directory)
                installed = true
            } catch {
                if !Task.isCancelled { problem = "Couldn’t install Kokoro. Check your connection and available space." }
            }
        }
    }

    @concurrent nonisolated static func unpack(_ archive: URL, beside destination: URL) async throws -> URL {
        let data = try Data(contentsOf: archive, options: .mappedIfSafe)
        guard data.count == 103394124,
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined()
                == "0d24bbf80526456bd8640f9f484cd1c333aee8a936e618ac44e619eafb79aec9" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try Task.checkCancellation()
        let fm = FileManager.default, root = destination.deletingLastPathComponent()
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        guard safeFolder(root) else { throw CocoaError(.fileWriteNoPermission) }
        let stage = root.appending(path: ".kokoro-" + UUID().uuidString, directoryHint: .isDirectory)
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let tar = Process()
            tar.executableURL = URL(filePath: "/usr/bin/tar")
            tar.environment = ["COPYFILE_DISABLE": "1"]
            tar.arguments = ["--no-mac-metadata", "-xzf", archive.path, "-C", stage.path,
                             "kokoro_frontend.mlmodelc", "kokoro_backend.mlmodelc",
                             "voices/af_heart.bin", "voices/am_michael.bin"]
            try tar.run()
            tar.waitUntilExit()
            guard tar.terminationStatus == 0, valid(stage) else { throw CocoaError(.fileReadCorruptFile) }
            return stage
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    func cancelDownload() { transfer?.cancel() }

    func remove() {
        guard canRemove else { return }
        do {
            try FileManager.default.trashItem(at: directory, resultingItemURL: nil)
            installed = false
            problem = nil
        } catch { problem = "Couldn’t move Kokoro to Trash." }
    }
}
