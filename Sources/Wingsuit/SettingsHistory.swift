import SwiftUI

/// Selecting a saved chat opens its transcript without changing the running task.
struct SettingsHistory: View {
    let model: SettingsModel
    @State private var query = ""
    @State private var topChat: Int?
    @State private var deletingAll = false
    @AppStorage("chatOrder") private var order = ChatIndex.Order.recent

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let problem = model.historyProblem {
                HStack {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                    Button("Reload Chats") { model.onShowHistory?() }
                }
            }
            if let chat = model.selectedChat {
                ChatDetail(model: model, chat: chat, search: term)
                    .id(chat.id)
            } else if model.historyProblem == nil || !model.sections.isEmpty || !model.taskRecords.isEmpty {
                chatList
            }
        }
        .onAppear { model.onShowHistory?() }
        .onChange(of: model.sections.isEmpty) { _, empty in
            if empty { query = ""; topChat = nil }
        }
        .onChange(of: term) { _, _ in topChat = nil }
        .onChange(of: order) { _, _ in topChat = nil }
    }

    private var chatList: some View {
        let index = ChatIndex(model.sections, query: term, order: order, tasks: model.taskRecords)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Button("New Chat", systemImage: "square.and.pencil") { model.startNewChat() }
                    .fixedSize().disabled(model.busyWithTask)
                    .help("Start a fresh conversation and keep saved chats.")
                SettingsSearch(prompt: "Search chats and models", text: $query) {
                    model.selectedChatID = index.first
                }
                Menu {
                    Picker("Sort by", selection: $order) {
                        ForEach(ChatIndex.Order.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.inline)
                } label: {
                    Label(order.rawValue, systemImage: "arrow.up.arrow.down")
                }
                .fixedSize()
                .accessibilityLabel("Sort chats")
                .accessibilityValue(order.rawValue)
                .help("Sort chats · \(order.rawValue)")
                Button("Delete All", systemImage: "trash", role: .destructive) { deletingAll = true }
                    .fixedSize().disabled(model.busyWithTask || model.sections.isEmpty)
                    .help("Delete all chats, including those outside this search")
                    .confirmationDialog("Delete all chats on this Mac?", isPresented: $deletingAll, titleVisibility: .visible) {
                        Button("Delete All Chats", role: .destructive) { model.deleteChats() }
                            .disabled(model.busyWithTask)
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        Text("This permanently deletes every chat, including hidden results, activity, paused tasks, replay recordings and scores. Memory, instructions and captures in Pictures stay.")
                    }
            }
            if index.groups.isEmpty && index.unlinked.isEmpty {
                let empty = model.sections.isEmpty
                ContentUnavailableView {
                    Label(empty ? "No chats yet" : "No matching chats",
                          systemImage: empty ? "bubble.left.and.bubble.right" : "magnifyingglass")
                } actions: {
                    if !empty { Button("Clear Search") { query = "" } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(index.unlinked) { task in
                            SavedTask(model: model, record: task, showTitle: true)
                                .padding(10)
                                .background(Color.accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                        }
                        ForEach(index.groups) { group in
                            if !group.id.isEmpty {
                                Text(verbatim: group.id)
                                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(Color.accentColor)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .padding(.vertical, 4).accessibilityAddTraits(.isHeader)
                            }
                            ForEach(group.rows) { row in
                                ChatRow(row: row, order: order, model: model) { model.selectedChatID = row.id }
                                    .id(row.id)
                            }
                        }
                    }
                    .scrollTargetLayout()
                    .padding(.bottom, 4)
                }
                .scrollPosition(id: $topChat, anchor: .top)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .id([term, order.rawValue])
            }
        }
    }
}

private struct DeleteChat: View {
    let model: SettingsModel
    let chat: History.Section
    @State private var candidate: History.Section?
    @State private var hovered = false

    var body: some View {
        Button(role: .destructive) { candidate = chat } label: {
            Image(systemName: "trash")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(hovered ? Color.red : Color.accentColor)
                .frame(width: 30, height: 30)
                .background(hovered ? Color.red.opacity(0.10) : .clear, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busyWithTask)
        .accessibilityLabel("Delete chat " + chat.chatTitle)
        .help("Delete this chat")
        .onHover { hovered = $0 }
        .confirmationDialog("Delete this chat?", isPresented: Binding(
            get: { candidate != nil }, set: { if !$0 { candidate = nil } }
        ), titleVisibility: .visible, presenting: candidate) { saved in
            Button("Delete Chat", role: .destructive) {
                guard !model.busyWithTask else { return }
                if model.onDeleteChat?(saved) != true, model.historyProblem == nil {
                    model.historyProblem = "Couldn’t delete this chat. Reopen Chats and try again."
                }
            }.disabled(model.busyWithTask)
            Button("Cancel", role: .cancel) {}
        } message: { saved in
            Text("Permanently delete “" + saved.chatTitle + "” from this Mac? Other chats, shared task data and unlinked older recordings stay.")
        }
    }
}

extension SettingsModel {
    func refreshChats(from history: History) {
        do {
            sections = try history.readSections()
            historyProblem = nil
        } catch {
            historyProblem = sections.isEmpty ? "Couldn’t read saved chats on this Mac."
                : "Couldn’t refresh chats. Showing the last loaded copy."
        }
    }

    func startNewChat() {
        guard !busyWithTask else { return }
        onForget?()
        selectedChatID = nil
        onNewChat?()
    }

    func deleteChats() {
        guard !busyWithTask, !sections.isEmpty else { return }
        onClearHistory?()
    }
}

private struct ChatTag: View {
    let label: String
    var strong = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Text(verbatim: label)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(strong ? Color.white : SettingsInk.text(scheme))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(strong ? Theme.cobalt : Color.accentColor.opacity(scheme == .dark ? 0.24 : 0.11),
                        in: RoundedRectangle(cornerRadius: 4))
    }
}

private struct ChatRow: View {
    let row: ChatIndex.Row
    let order: ChatIndex.Order
    let model: SettingsModel
    let open: () -> Void
    @State private var hovering = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let ink = SettingsInk.text(scheme)
        let names = row.recorded.isEmpty ? [row.model] : row.recorded
        let tags = names.filter { order != .model || $0 != row.model }
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 6) {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(verbatim: row.title).font(.system(size: 14, weight: .semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if let date = row.date {
                                Text(date.formatted(date: order == .model || order == .title ? .abbreviated : .omitted,
                                                    time: .shortened))
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(ink.opacity(0.82)).fixedSize()
                            }
                        }
                        if let preview = row.preview {
                            Text(verbatim: preview).font(.system(size: 12))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if !tags.isEmpty {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 4) { ForEach(tags, id: \.self) { ChatTag(label: $0) } }.fixedSize()
                                Text(verbatim: tags.joined(separator: "  ·  ")).font(.caption.weight(.medium))
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(row.title)
                DeleteChat(model: model, chat: row.chat)
            }
            ForEach(row.tasks) { task in
                Rectangle().fill(Color.accentColor.opacity(0.15)).frame(height: 1)
                SavedTask(model: model, record: task, showTitle: row.tasks.count > 1)
            }
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 9)
        .foregroundStyle(ink)
        .background(SettingsInk.card(scheme), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.accentColor.opacity(hovering ? 0.55 : 0.13)))
        .onHover { hovering = $0 }
    }
}

private struct ChatDetail: View {
    let model: SettingsModel
    let chat: History.Section
    let search: String
    @State private var renaming = false
    @State private var name = ""
    @FocusState private var editingName: Bool
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let transcript = ChatTranscript(chat)
        let tasks = model.taskRecords.filter { $0.resumable && chat.runIDs.contains($0.id) }
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button("All Chats", systemImage: "chevron.left") { model.selectedChatID = nil }
                    .keyboardShortcut("[", modifiers: .command)
                Spacer()
                if renaming {
                    Button("Cancel") { renaming = false }.keyboardShortcut(.cancelAction)
                    Button("Save", action: saveName)
                } else {
                    DeleteChat(model: model, chat: chat)
                    Button("Rename", systemImage: "pencil") {
                        name = chat.customTitle ?? chat.chatTitle
                        renaming = true
                    }
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                if renaming {
                    TextField("Leave blank to restore the original title", text: $name)
                        .accessibilityLabel("Chat title")
                        .focused($editingName)
                        .onAppear { editingName = true }
                        .onSubmit(saveName)
                } else {
                    Text(verbatim: chat.chatTitle).font(.system(size: 18, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                }
                HStack(spacing: 8) {
                    if let date = chat.date { Text(date.formatted(date: .abbreviated, time: .shortened)) }
                    if transcript.requests + transcript.tools > 0 {
                        Text("\(transcript.requests) model \(transcript.requests == 1 ? "request" : "requests")")
                        Text("\(transcript.tools) tool \(transcript.tools == 1 ? "call" : "calls")")
                    } else if !chat.modelName.isEmpty {
                        Label(chat.modelName, systemImage: "cpu").fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.callout).foregroundStyle(SettingsInk.text(scheme).opacity(0.85))
            }
            ScrollViewReader { reader in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(tasks) { task in
                            SavedTask(model: model, record: task, showTitle: tasks.count > 1)
                        }
                        ChatTranscriptView(transcript: transcript, search: search).padding(.bottom, 4)
                    }
                }
                .onAppear {
                    if let first = transcript.items.first(where: { $0.matches(search) }) {
                        reader.scrollTo(first.id, anchor: .top)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func saveName() {
        if model.onRenameChat?(chat, name.trimmingCharacters(in: .whitespacesAndNewlines)) == true {
            renaming = false
        }
    }

}

/// One sequence number and one clock per event, including corrections and
/// approvals. A tool's elapsed time is independent of its model's thinking time.
struct ChatTranscriptView: View {
    let transcript: ChatTranscript
    let search: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let events = transcript.items
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(events.enumerated()), id: \.element.id) { offset, item in
                let previous = offset > 0 ? events[offset - 1] : nil
                if offset > 0 {
                    Rectangle().fill(Color.accentColor.opacity(0.12)).frame(height: 1)
                }
                if item.day != (previous?.day ?? 0) {
                    Text(item.day < 0 ? "Previous day" : item.day == 0 ? "Day of request" : "Next day")
                        .font(.caption.weight(.medium)).foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 12).padding(.top, 6)
                }
                ActivityLine(item: item, number: offset + 1, previous: previous?.step, match: item.matches(search))
                    .id(item.id)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsInk.card(scheme))
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.accentColor.opacity(0.16)).allowsHitTesting(false))
    }
}

private struct ActivityLine: View {
    let item: ChatTranscript.Item
    let number: Int
    let previous: History.ModelStep?
    let match: Bool
    @Environment(\.colorScheme) private var scheme

    private var message: Bool {
        item.kind == .owner || item.kind == .question || item.kind == .reply
    }

    private var label: String {
        guard let step = item.step else { return item.key }
        if step.tool != nil, let previous, previous.model == step.model,
           previous.role == step.role, previous.source == step.source { return step.roleTitle }
        return step.roleTitle + " · " + step.model
    }

    @ViewBuilder private var tag: some View {
        if message || item.step != nil || item.kind == .input {
            ChatTag(label: label, strong: item.kind == .owner)
        } else {
            Text(verbatim: label).font(.system(size: 12, weight: .semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var words: some View {
        let action = item.step?.tool != nil ? item.key : ""
        let separator = action.isEmpty || item.summary.isEmpty ? "" : "  "
        let key = Text(verbatim: action).fontWeight(.semibold)
        return Text("\(key)\(separator + item.summary)")
            .font(.system(size: message ? 14 : 12))
            .lineSpacing(2).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var bodyText: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                tag
                if !item.summary.isEmpty || item.step?.tool != nil { words }
            }.fixedSize()
            VStack(alignment: .leading, spacing: 4) {
                tag
                if !item.summary.isEmpty || item.step?.tool != nil { words }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        let ink = SettingsInk.text(scheme)
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Text(String(format: "%02d", number)).font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(ink.opacity(0.78)).frame(minWidth: 17, alignment: .trailing)
                .accessibilityLabel("Event \(number)")
            Image(systemName: item.icon).font(.system(size: 13, weight: .medium))
                .foregroundStyle(item.kind == .issue ? Color.red : Color.accentColor)
                .frame(width: 18).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                bodyText
                if let purpose = item.step?.purpose {
                    Text("\(Text("Intent").fontWeight(.semibold))  \(purpose)")
                        .font(.system(size: 13)).lineSpacing(2).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let context = item.taskContext {
                    Text(verbatim: context)
                        .font(.system(size: 12)).lineSpacing(2).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let observation = item.observation {
                    Label(observation + " · Outcome unverified", systemImage: "eye")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                }
                ForEach(item.parts.indices, id: \.self) { index in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        Text("•").foregroundStyle(Color.accentColor).accessibilityHidden(true)
                        Text(verbatim: item.parts[index])
                            .lineSpacing(2).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.system(size: 13))
                    .padding(.leading, 4)
                }
            }
            if let duration = item.step?.duration {
                Text(verbatim: duration)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(Color.accentColor).fixedSize()
                    .accessibilityLabel((item.step?.tool == nil ? "Model time " : "Tool time ") + duration)
            }
            if !item.clock.isEmpty {
                Text(verbatim: item.clock)
                    .font(.system(size: 11, weight: .regular).monospacedDigit())
                    .foregroundStyle(ink.opacity(0.80)).fixedSize()
                    .padding(.leading, 4)
            }
        }
        .foregroundStyle(ink)
        .padding(.horizontal, 10).padding(.vertical, message ? 10 : 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(match ? 0.12 : 0))
        .overlay(alignment: .leading) {
            if match { Rectangle().fill(Color.accentColor).frame(width: 3) }
        }
        .accessibilityElement(children: .combine)
        .help(item.step.map { $0.roleTitle + " · " + $0.model + " · " + $0.source } ?? item.title)
    }
}

private struct SavedTask: View {
    let model: SettingsModel
    let record: TaskRecord
    let showTitle: Bool
    @State private var expanded = false
    @Environment(\.colorScheme) private var scheme

    private var running: Bool { record.phase == .running }
    private var resumeHint: String {
        let main = model.choice?.model ?? "the selected model"
        let fast = model.fastChoice.flatMap { $0.provider.needsKey ? " Fast navigation may use " + $0.source + "." : nil } ?? ""
        return "Resume shares this task with " + main + " and checks the current screen." + fast
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if showTitle {
                Text(verbatim: record.original).font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 7) {
                Button { expanded.toggle() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                        ChatTag(label: running ? "In progress" : "Paused")
                        Text("\(record.parts.filter { $0.status == .done }.count) of \(record.parts.count) complete")
                            .font(.caption).monospacedDigit()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(expanded ? "Hide task progress" : "Show task progress")
                Spacer(minLength: 0)
                if running {
                    Button("Pause", systemImage: "pause.fill") { model.onPauseTask?() }
                } else {
                    Button("Resume", systemImage: "play.fill") { model.onResumeTask?(record.id) }
                        .disabled(model.busyWithTask).help(resumeHint).accessibilityHint(resumeHint)
                }
            }
            .controlSize(.small)
            if expanded {
                ForEach(record.parts) { part in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Image(systemName: part.closed ? (part.status == .done ? "checkmark.circle" : "exclamationmark.circle") :
                                (part.status == .doing ? "circle.dotted" : "circle"))
                            .foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: part.text)
                            if let evidence = part.evidence ?? part.observation {
                                Text(verbatim: evidence).font(.caption)
                            }
                        }
                    }
                }
                ForEach(record.events.filter { $0.intent == nil }) { event in
                    Text(verbatim: "Awaiting review · " + event.words)
                }
                if !running { Text(verbatim: resumeHint).font(.caption) }
            }
        }
        .font(.callout).foregroundStyle(SettingsInk.text(scheme))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
