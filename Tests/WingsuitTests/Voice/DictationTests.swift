import AVFoundation
import Foundation
import Testing
@testable import Wingsuit

extension AllChecks.VoiceChecks {
    @Test func theNamesListNeverHoldsAnAnswerOrAStop() {
        #expect(DictationWords.parse("Ghostty, Supabase\n Dr. Nakamura ,ghostty,, 42") == ["Ghostty", "Supabase", "Dr. Nakamura"])
        #expect(DictationWords.parse("yes, Go ahead, no, don't, stop, Cancel that") == [])
        #expect(DictationWords.parse("") == [])
    }

    @Test func aRecordingKeepsAShortLeadAndDropsAnEndlessTurn() {
        let quiet = TurnRecording(sampleRate: 100)
        for _ in 0..<50 { quiet.append(Array(repeating: 0, count: 100)) }
        quiet.speech(true)
        for _ in 0..<20 { quiet.append(Array(repeating: 1, count: 100)) }
        let audio = quiet.take() ?? []
        #expect(audio.filter { $0 == 1 }.count == 2000)
        #expect((300...600).contains(audio.count - 2000))
        #expect(quiet.take() == nil)

        let endless = TurnRecording(sampleRate: 100)
        endless.speech(true)
        for _ in 0..<302 { endless.append(Array(repeating: 1, count: 100)) }
        #expect(endless.take() == nil)
    }

    @Test func aSavedDictationIsPrivateAndReadable() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "wingsuit-dictations-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let entry = SavedDictations.Entry(heard: "Open Ghostty.", model: "nano-8bit", echoCancelled: true, duringReply: false)
        let samples = (0..<4800).map { Float(sin(Double($0) / 10)) * 0.5 }
        let date = Date()
        try SavedDictations.write(samples, rate: 48_000, entry: entry, to: folder, at: date)
        try SavedDictations.write(samples, rate: 48_000, entry: entry, to: folder, at: date.addingTimeInterval(1))
        // The same moment never replaces a recording the owner may have corrected.
        #expect(throws: CocoaError.self) { try SavedDictations.write(samples, rate: 48_000, entry: entry, to: folder, at: date) }

        func mode(_ url: URL) throws -> Int {
            try #require(FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int)
        }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        #expect(try mode(folder) == 0o700 && files.count == 5)
        for file in files { #expect(try mode(file) == 0o600) }

        let lines = try String(contentsOf: folder.appending(path: "dictations.jsonl"), encoding: .utf8).split(separator: "\n")
        let saved = try lines.map { try JSONDecoder().decode(SavedDictations.Entry.self, from: Data($0.utf8)) }
        #expect(saved.map(\.heard) == ["Open Ghostty.", "Open Ghostty."])
        let name = try #require(saved.first?.file)
        #expect(try String(contentsOf: folder.appending(path: name + ".txt"), encoding: .utf8) == "Open Ghostty.\n")

        let audio = try AVAudioFile(forReading: folder.appending(path: name + ".wav"))
        #expect(audio.fileFormat.sampleRate == 48_000 && audio.fileFormat.channelCount == 1 && audio.length == 4800)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4800))
        try audio.read(into: buffer)
        let read = try #require(buffer.floatChannelData)
        #expect((0..<4800).allSatisfy { abs(read[0][$0] - samples[$0]) < 0.0001 })
    }
}
