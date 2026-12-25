import AppKit
import SwiftUI

/// The owner's own dictations, kept on this Mac to correct and to test speech recognition with.
/// Off unless the owner turns it on in Settings → Voice. Each turn is a recording and a text file
/// to correct; `dictations.jsonl` keeps what was heard. Nothing here is sent anywhere.
enum SavedDictations {
    static let key = "saveDictations"
    static var on: Bool { UserDefaults.standard.bool(forKey: key) }
    static let folder = URL.applicationSupportDirectory.appending(path: "Wingsuit/Dictations", directoryHint: .isDirectory)

    /// What is kept about a turn besides its audio.
    struct Entry: Codable, Equatable {
        var file = ""
        let heard: String
        let model: String
        let echoCancelled: Bool
        /// The owner spoke while Wingsuit was reading a reply aloud.
        let duringReply: Bool
    }

    /// Makes the folder, for this account only. A link in its place is refused.
    static func prepare(_ folder: URL = folder) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
            throw CocoaError(.fileWriteNoPermission)
        }
    }

    static func write(_ samples: [Float], rate: Double, entry: Entry, to folder: URL = folder, at date: Date = Date()) throws {
        try prepare(folder)
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss.SSS"
        var entry = entry
        entry.file = stamp.string(from: date)
        try create(wave(samples, rate: rate), at: folder.appending(path: entry.file + ".wav"))
        try create(Data((entry.heard + "\n").utf8), at: folder.appending(path: entry.file + ".txt"))
        let log = folder.appending(path: "dictations.jsonl")
        if !FileManager.default.fileExists(atPath: log.path) { try create(Data(), at: log) }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: JSONEncoder().encode(entry) + Data("\n".utf8))
    }

    private static func create(_ data: Data, at file: URL) throws {
        guard !FileManager.default.fileExists(atPath: file.path),
              FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600])
        else { throw CocoaError(.fileWriteUnknown) }
    }

    /// 16-bit mono WAV at the microphone's own rate.
    static func wave(_ samples: [Float], rate: Double) -> Data {
        var data = Data(capacity: 44 + samples.count * 2)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        let rate = UInt32(rate.rounded()), bytes = UInt32(samples.count * 2)
        data.append(contentsOf: Array("RIFF".utf8)); add(36 + bytes)
        data.append(contentsOf: Array("WAVEfmt ".utf8)); add(UInt32(16))
        add(UInt16(1)); add(UInt16(1)); add(rate); add(rate * 2); add(UInt16(2)); add(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); add(bytes)
        for sample in samples { add(Int16((max(-1, min(1, sample)) * 32767).rounded())) }
        return data
    }
}

/// The audio of the turn being spoken, held in memory until its words are final. The audio thread
/// appends; the main thread says when speech began and saves it.
final class TurnRecording: @unchecked Sendable {
    /// Silence kept before the first word, and the longest turn worth keeping.
    static let lead = 3.0, longest = 300.0

    private let lock = NSLock()
    private let rate: Double
    private var samples: [Float] = []
    private var speaking = false
    private var tooLong = false

    init(sampleRate: Double) { rate = sampleRate }

    func append(_ piece: [Float]) {
        lock.withLock {
            guard !tooLong else { return }
            samples += piece
            let kept = Int(rate * Self.lead)
            if !speaking, samples.count > kept * 2 { samples.removeFirst(samples.count - kept) }
            if speaking, Double(samples.count) > rate * Self.longest {
                tooLong = true
                samples = []
            }
        }
    }

    /// True from the first word; false again when that was only a tap or a click.
    func speech(_ began: Bool) { lock.withLock { speaking = began } }

    /// Hands over the audio, or nil when the turn was too long to keep.
    func take() -> [Float]? {
        lock.withLock {
            defer { samples = [] }
            return samples.isEmpty ? nil : samples
        }
    }

    /// Writes the turn away from the main thread, unless nothing was heard or the owner has turned
    /// the switch off since the turn began.
    func save(_ entry: SavedDictations.Entry) {
        guard SavedDictations.on, !entry.heard.isEmpty, let audio = take() else { return }
        let rate = rate
        Task.detached(priority: .utility) {
            do { try SavedDictations.write(audio, rate: rate, entry: entry) }
            catch { debugLog("could not save a dictation (\(error))") }
        }
    }
}

/// Settings → Voice → Listening → Save My Dictations.
struct SavedDictationsRow: View {
    @AppStorage(SavedDictations.key) private var saving = false
    @State private var failed = false

    var body: some View {
        SettingRow("Save My Dictations",
                   failed ? "Couldn\u{2019}t open the Dictations folder." : "Recordings and their text, unencrypted, on this Mac only.") {
            HStack(spacing: 10) {
                Button("Show") {
                    do {
                        try SavedDictations.prepare()
                        failed = !NSWorkspace.shared.open(SavedDictations.folder)
                    } catch { failed = true }
                }
                .accessibilityLabel("Show saved dictations")
                Toggle("Save My Dictations", isOn: $saving).labelsHidden().toggleStyle(.switch)
                    .help("Correct the text files to measure and improve recognition of your voice.")
            }
        }
    }
}
