import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.ShellChecks {
    @Test func pocketRepliesDoNotDownloadDuringStartupOrSpeech() async throws {
        let root = Project.scratch("pocket-uninstalled")
        defer { try? FileManager.default.removeItem(at: root) }
        let speech = PocketReplySpeech(directory: root) { _, _ in
            Issue.record("Speech must never download a model")
            throw CancellationError()
        }
        #expect(!speech.installed && !speech.downloading && speech.problem == nil)
        for voice in ["alba", "javert", "../other"] {
            do {
                try await speech.stream("Test", voice: voice) { _ in Issue.record("No voice is installed") }
                Issue.record("Uninstalled voice accepted")
            } catch {}
        }
        #expect(!speech.installed && !speech.downloading && speech.problem != nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(files.isEmpty)
    }

    @Test func pocketRepliesCancelAnExplicitDownloadWithoutPublishingPartialFiles() async throws {
        let root = Project.scratch("pocket-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        let speech = PocketReplySpeech(directory: root) { folder, _ in
            try Data([1]).write(to: folder.appending(path: "arch.json"))
            try await Task.sleep(for: .seconds(10))
            return folder
        }
        speech.download()
        #expect(speech.downloading && !speech.installed)
        for _ in 0..<50 {
            if !(try FileManager.default.contentsOfDirectory(atPath: root.path)).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(speech.downloading)
        speech.cancelDownload()
        #expect(!speech.downloading && !speech.installed && speech.progress == nil)
        for _ in 0..<50 {
            if (try FileManager.default.contentsOfDirectory(atPath: root.path)).isEmpty { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(files.isEmpty && speech.problem == nil)
    }

    @Test func pocketRepliesConvertEverySampleToLittleEndianPCM() {
        let bytes = PocketReplySpeech.pcm16([-2, -1, -0.5, 0, 0.5, 1, 2, .nan, .infinity])
        #expect(Array(bytes) == [0, 128, 0, 128, 0, 192, 0, 0, 0, 64, 255, 127, 255, 127, 0, 0, 0, 0])
        #expect(PocketReplySpeech.pcm16([]).isEmpty)
    }
}
