import Foundation

/// One model step of a task, as numbers: written as one JSON line to steps.jsonl beside History,
/// and the History line about the step is written from it. Durations are in seconds. The moments
/// (`firstByte` to `screenSettled`) are counted from the request going out, and are nil when that
/// part never came.
package struct StepRecord: Codable, Sendable, Equatable {
    /// What kind of event this line is, for a log that will hold other kinds as well.
    package var event = "step"
    /// When the request went out, by the wall clock, for people reading the log.
    package var time: Date
    /// The same for every step of one task.
    package var task: String
    /// 1 for a task's first recorded step, then 2, 3…
    package var step: Int
    package var model: String
    package var provider: String
    /// Capture and control lookup. Settling is timed with the preceding action.
    package var looking: Double
    package var firstByte: Double?
    package var callParsed: Double?
    package var replyEnded: Double?
    package var actionPosted: Double?
    package var screenSettled: Double?
    /// Carrying out calls while the reply was still coming; not counted as the model's time.
    package var acting: Double
    /// Image bytes in this request, including reused pictures, before base64 encoding.
    package var pictureBytes: Int

    package init(time: Date, task: String, step: Int, model: String, provider: String, looking: Double,
                 firstByte: Double?, callParsed: Double?, replyEnded: Double?, actionPosted: Double?,
                 screenSettled: Double?, acting: Double, pictureBytes: Int) {
        self.time = time
        self.task = task
        self.step = step
        self.model = model
        self.provider = provider
        self.looking = looking
        self.firstByte = firstByte
        self.callParsed = callParsed
        self.replyEnded = replyEnded
        self.actionPosted = actionPosted
        self.screenSettled = screenSettled
        self.acting = acting
        self.pictureBytes = pictureBytes
    }

    /// How long the model took: from the request going out to the reply's end, without the time
    /// spent acting meanwhile.
    package var modelSeconds: Double? { replyEnded.map { max(0, $0 - acting) } }

    /// The whole step, from starting to look to the screen settling after its action (or to the
    /// reply's end when nothing had to settle).
    package var seconds: Double { looking + max(replyEnded ?? 0, screenSettled ?? 0) }

    /// "step: looking 0.31 s, model 1.85 s, acting 0.44 s; timings: first byte 0.41 s, …", the
    /// line History has always had for a step: where its time went, then when each part came.
    package var historyLine: String {
        func since(_ seconds: Double?) -> String { seconds.map { String(format: "%.2f s", $0) } ?? "\u{2014}" }
        let spent = String(format: "looking %.2f s, model %.2f s, acting %.2f s", looking, modelSeconds ?? 0, acting)
        return "step: \(spent); timings: first byte \(since(firstByte)), call parsed \(since(callParsed)), "
            + "reply ended \(since(replyEnded)), action posted \(since(actionPosted)), screen settled \(since(screenSettled))"
    }

    private enum CodingKeys: String, CodingKey {
        case event, time, task, step, model, provider, looking, firstByte, callParsed, replyEnded,
             actionPosted, screenSettled, acting, pictureBytes
    }

    /// Every field on every line, a part that never came as null, so a reader never has to guess
    /// whether a field was left out.
    package func encode(to encoder: Encoder) throws {
        var line = encoder.container(keyedBy: CodingKeys.self)
        try line.encode(event, forKey: .event)
        try line.encode(time, forKey: .time)
        try line.encode(task, forKey: .task)
        try line.encode(step, forKey: .step)
        try line.encode(model, forKey: .model)
        try line.encode(provider, forKey: .provider)
        try line.encode(looking, forKey: .looking)
        try line.encode(firstByte, forKey: .firstByte)
        try line.encode(callParsed, forKey: .callParsed)
        try line.encode(replyEnded, forKey: .replyEnded)
        try line.encode(actionPosted, forKey: .actionPosted)
        try line.encode(screenSettled, forKey: .screenSettled)
        try line.encode(acting, forKey: .acting)
        try line.encode(pictureBytes, forKey: .pictureBytes)
    }

    /// The names of every field a line carries, in order.
    package static let fields = ["event", "time", "task", "step", "model", "provider", "looking", "firstByte",
                                 "callParsed", "replyEnded", "actionPosted", "screenSettled", "acting", "pictureBytes"]
}

/// steps.jsonl: one `StepRecord` per line, only ever added to.
package struct StepLog: Sendable {
    package let file: URL

    package init(file: URL) {
        self.file = file
    }

    /// The log beside a History file.
    package init(besideHistory history: URL) {
        file = history.deletingLastPathComponent().appending(path: "steps.jsonl")
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    /// Adds one line. A log that cannot be written is skipped: timing must never stop a task.
    package func append(_ record: StepRecord) {
        guard var line = try? Self.encoder().encode(record) else { return }
        line.append(0x0A)
        PrivateLog.append(line, to: file)
    }

    /// Every step line in the log; lines of other kinds, or that cannot be read, are passed over.
    package func read() -> [StepRecord] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").compactMap { line in
            guard let record = try? decoder.decode(StepRecord.self, from: Data(line.utf8)), record.event == "step" else { return nil }
            return record
        }
    }
}

/// Seconds per step for each model, as a plain table (wingsuit-tools steps).
package enum StepTable {
    package static func render(_ records: [StepRecord]) -> String {
        guard !records.isEmpty else { return "No steps recorded yet." }
        func mean(_ values: [Double]) -> Double { values.isEmpty ? 0 : values.reduce(0, +) / Double(values.count) }
        func median(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return 0 }
            let middle = sorted.count / 2
            return sorted.count % 2 == 1 ? sorted[middle] : (sorted[middle - 1] + sorted[middle]) / 2
        }
        func seconds(_ value: Double) -> String { String(format: "%.2f", value) }
        let header = ["model", "steps", "s/step median", "s/step mean", "looking", "first byte", "model", "acting", "picture KB"]
        var rows: [[String]] = []
        let groups = Dictionary(grouping: records) { "\($0.provider) \($0.model)" }
        for name in groups.keys.sorted() {
            let steps = groups[name] ?? []
            rows.append([name, "\(steps.count)", seconds(median(steps.map(\.seconds))), seconds(mean(steps.map(\.seconds))),
                         seconds(mean(steps.map(\.looking))), seconds(mean(steps.compactMap(\.firstByte))),
                         seconds(mean(steps.compactMap(\.modelSeconds))), seconds(mean(steps.map(\.acting))),
                         String(format: "%.0f", mean(steps.map { Double($0.pictureBytes) }) / 1024)])
        }
        let widths = header.indices.map { column in ([header] + rows).map { $0[column].count }.max() ?? 0 }
        func line(_ cells: [String]) -> String {
            cells.enumerated().map { column, cell in
                column == 0 ? cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
                            : String(repeating: " ", count: widths[column] - cell.count) + cell
            }.joined(separator: "  ")
        }
        return ([line(header)] + rows.map(line)).joined(separator: "\n") + "\n\nSeconds; looking, first byte, model and acting are means per step."
    }
}
