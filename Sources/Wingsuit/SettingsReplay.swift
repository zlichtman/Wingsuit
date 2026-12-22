import AppKit
import SwiftUI

struct TaskRecordingCard: View {
    let consent: RecordingConsent
    @State private var selection: Selection?
    @State private var details = false
    private struct Selection: Identifiable {
        let replay: TaskReplay
        var id: URL { replay.folder }
    }

    init(consent: RecordingConsent = .shared) {
        self.consent = consent
    }

    var body: some View {
        SettingsCard("Offline Task Review", icon: "clock.arrow.circlepath") {
            VStack(alignment: .leading, spacing: 8) {
                SettingRow("Save the Next Active Task") {
                    Toggle("Save the Next Active Task", isOn: Binding(get: { consent.armed }, set: {
                        consent.status = nil
                        consent.armed = $0
                    }))
                    .labelsHidden().toggleStyle(.switch)
                    .accessibilityHint("Screenshots and text may be sensitive and are saved unencrypted on this Mac.")
                }
                Text("Screenshots and text may be sensitive. Files are saved **unencrypted** on this Mac.")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 12) {
                    Button {
                        details.toggle()
                    } label: {
                        Label("What’s Saved", systemImage: details ? "chevron.down" : "chevron.right")
                    }
                    .buttonStyle(.link).accessibilityValue(details ? "Expanded" : "Collapsed")
                    Spacer()
                    Button("Open Recording", systemImage: "folder", action: choose)
                }
                if details {
                    Text("Includes visible controls, your requests, resumed work, model replies, actions and results. Saving turns off after one task or when you quit. Clear History removes these files.")
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let status = consent.status {
                    Text(status).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .sheet(item: $selection) { item in ReplayReview(replay: item.replay, review: item.replay.review) }
    }

    private func choose() {
        let root = TaskRecording.root(besideHistory: History().file)
        let panel = NSOpenPanel()
        panel.title = "Choose a task recording folder"
        panel.prompt = "Review"
        if FileManager.default.fileExists(atPath: root.path) { panel.directoryURL = root }
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            selection = Selection(replay: try TaskReplay(folder: folder))
            consent.status = nil
        }
        catch { consent.status = "Choose a completed task folder containing task.json." }
    }
}

private struct ReplayReview: View {
    let replay: TaskReplay
    @State var review: TaskReview
    @State private var index = 0
    @State private var picture: CGImage?
    @State private var status: String?
    @State private var running = false
    @Environment(\.dismiss) private var dismiss
    private var step: RecordedTask.Step { replay.trace.steps[index] }
    private var ownerUpdates: String {
        let current = step
        return current.corrections.enumerated().map { offset, words in
            let position = current.afterTool?[offset] ?? 0
            guard position > 0, position <= current.tools.count else { return "Owner update\n" + words }
            return "Owner update after call #\(current.tools[position - 1].number)\n" + words
        }.joined(separator: "\n\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Task Review").font(.title2.bold())
                Spacer()
                Button("Replay Offline", systemImage: "play") { run() }.disabled(running)
                Button("Close") { dismiss() }.disabled(running)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(replay.trace.request).font(.headline).textSelection(.enabled)
                    Text(replay.trace.started.formatted() + " · " + replay.trace.source + " · " + replay.trace.model)
                        .foregroundStyle(.secondary)
                    if replay.trace.resumed != nil { Text("Resumed task").font(.caption) }
                    if !replay.trace.updates.isEmpty {
                        Text("Startup updates\n" + replay.trace.updates.joined(separator: "\n")).textSelection(.enabled)
                    }
                    if let problem = replay.trace.problem {
                        Text(problem).foregroundStyle(.secondary)
                    } else if replay.trace.finalPhase == .paused { Text("Task paused") }
                    else if replay.trace.stopped { Text("Task stopped") }
                    Divider()
                    HStack {
                        Button("Previous", systemImage: "chevron.left") { index -= 1 }.disabled(index == 0)
                        Text("Step \(index + 1) of \(replay.trace.steps.count)").monospacedDigit()
                        Button("Next", systemImage: "chevron.right") { index += 1 }.disabled(index + 1 >= replay.trace.steps.count)
                        Spacer()
                        Text(step.app + " · " + (step.driver ? "Driver" : "Planner") + " · " + step.model).font(.callout)
                    }
                    if let picture {
                        Image(decorative: picture, scale: 1).resizable().scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 340).accessibilityLabel("Recorded screen for step \(index + 1)")
                    } else { Text("Missing or unreadable picture").foregroundStyle(.red) }
                    if !step.controls.isEmpty {
                        DisclosureGroup("Visible controls (\(step.controls.count))") {
                            Text(Executor.describe(step.controls.map(\.mark))).font(.callout).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let detail = step.detail {
                        Text(detail + (step.modelSeconds.map { " · " + StepReport.tenths($0) + " s" } ?? ""))
                    }
                    if let check = step.verification {
                        Text("Verifier · " + check.model + " · " + StepReport.tenths(check.seconds) + " s\n" + check.detail)
                            .font(.callout).textSelection(.enabled)
                    }
                    if step.contextRestart == true { Text("Model context restarted").font(.callout) }
                    ForEach(step.tools, id: \.number) { tool in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("#\(tool.number)  " + tool.name).font(.headline)
                                Text(StepReport.tenths(tool.seconds) + " s").foregroundStyle(.secondary)
                                if tool.interrupted { Text("Interrupted").font(.callout.bold()) }
                                Spacer()
                                flag("Wrong turn", number: tool.number, values: $review.wrongTurns)
                                flag("Unneeded ask", number: tool.number, values: $review.unneededAsks)
                            }
                            Text(tool.arguments).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                            Text(tool.result).textSelection(.enabled)
                            if !tool.gates.isEmpty {
                                Text(tool.gates.map { $0.input.replayLabel + " → " + $0.decision.replayLabel }
                                    .joined(separator: " · ")).font(.caption)
                            }
                        }
                        .padding(10).background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if let reply = step.reply, !reply.isEmpty { Text(reply).textSelection(.enabled) }
                    if !step.corrections.isEmpty { Text(ownerUpdates).textSelection(.enabled) }
                    Divider()
                    Text("Review the original result").font(.headline)
                    Text("Check the final state independently. Mark detours and unnecessary questions on the relevant calls. A false done is a claim of success contradicted by evidence.")
                        .font(.callout).foregroundStyle(.secondary)
                    decision("Verified completion", value: $review.verifiedCompletion)
                    decision("False done", value: $review.falseDone)
                    TextField("Evidence from the app or task result", text: $review.evidence, axis: .vertical)
                        .lineLimit(2...5).textFieldStyle(.roundedBorder)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let status { Text(status).font(.callout).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Text("\(review.wrongTurns.count) wrong turns · \(review.unneededAsks.count) unneeded asks")
                Spacer()
                Button("Save review") {
                    do { try replay.save(review); status = "Saved · " + review.summary }
                    catch { status = "Couldn’t save this review." }
                }.disabled(!review.complete || running)
            }
        }
        .padding(20).frame(width: 720, height: 630)
        .onChange(of: index, initial: true) { _, _ in picture = try? replay.picture(step).image }
    }

    private func decision(_ title: String, value: Binding<Bool?>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Picker(title, selection: value) {
                Text("Unreviewed").tag(Bool?.none)
                Text("Yes").tag(Bool?.some(true))
                Text("No").tag(Bool?.some(false))
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
        }
    }

    private func flag(_ title: String, number: Int, values: Binding<Set<Int>>) -> some View {
        Toggle(title, isOn: Binding(get: { values.wrappedValue.contains(number) }, set: {
            if $0 { values.wrappedValue.insert(number) } else { values.wrappedValue.remove(number) }
        })).toggleStyle(.checkbox)
    }

    private func run() {
        running = true
        status = "Replaying stored observations and responses."
        Task {
            defer { running = false }
            do { status = try await replay.run().summary }
            catch { status = "Couldn’t replay this recording. Check the saved files." }
        }
    }
}
