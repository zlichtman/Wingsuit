import SwiftUI
import WingsuitKernel

struct SettingRow<Content: View>: View {
    let title: String
    let caption: String
    let control: Content
    init(_ title: String, _ caption: String = "", @ViewBuilder control: () -> Content) {
        self.title = title
        self.caption = caption
        self.control = control()
    }
    var body: some View {
        HStack(spacing: 20) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.medium)
                if !caption.isEmpty {
                    Text(caption).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            control
        }
    }
}

private struct SelectionTile<Content: View>: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    let content: Content
    init(_ title: String, selected: Bool, action: @escaping () -> Void, @ViewBuilder content: () -> Content) {
        self.title = title
        self.selected = selected
        self.action = action
        self.content = content()
    }
    var body: some View {
        Button(action: action) {
            VStack(spacing: 9) {
                content
                HStack(spacing: 6) {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? Color.accentColor : .secondary)
                    Text(title).font(.system(size: 13, weight: .medium))
                }
            }
            .padding(11).frame(maxWidth: .infinity)
            .background(selected ? Color.accentColor.opacity(0.075) : Color.primary.opacity(0.025),
                        in: RoundedRectangle(cornerRadius: 13))
            .overlay(RoundedRectangle(cornerRadius: 13)
                .strokeBorder(selected ? Color.accentColor : .primary.opacity(0.12), lineWidth: selected ? 1.6 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct WingsPane: View {
    let model: SettingsModel

    var body: some View {
        HStack(spacing: 12) {
            ForEach(ComposerStyle.displayOrder, id: \.self) { style in
                SelectionTile(style.title, selected: model.style == style,
                              action: { if model.style != style { model.onStyle?(style) } }) {
                    ComposerStyleShot(style: style, art: model.art)
                        .frame(height: 112)
                        .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .accessibilityLabel(style.title)
                .help(style == .notch ? notchHint : style.title)
            }
        }
        SettingsCard("Position", icon: "rectangle.topthird.inset.filled") {
            PositionPicker(centered: model.centered, select: choosePosition)
                .frame(maxWidth: .infinity)
                .fixedSize(horizontal: false, vertical: true)
                .help(model.hasNotch ? "Open below the notch or where you left Wingsuit."
                                     : "On this display, Below Notch centers Wingsuit under the menu bar.")
        }
    }

    private var notchHint: String {
        model.hasNotch ? "Following activity at the notch uses Screen Recording on this Mac."
                       : "On this display the wings stay on the bar."
    }

    func choosePosition(_ centered: Bool) {
        model.chooseOpening(centered: centered)
    }

    /// A native segment sends an action even when its selection stays the same.
    /// This lets a second click bring a dragged composer back to the middle.
    private struct PositionPicker: NSViewRepresentable {
        let centered: Bool
        let select: @MainActor (Bool) -> Void

        @MainActor final class Coordinator: NSObject {
            var select: @MainActor (Bool) -> Void
            init(select: @escaping @MainActor (Bool) -> Void) { self.select = select }

            @objc func choose(_ control: NSSegmentedControl) {
                guard control.selectedSegment >= 0 else { return }
                select(control.selectedSegment == 0)
            }
        }

        func makeCoordinator() -> Coordinator { Coordinator(select: select) }

        func makeNSView(context: Context) -> NSSegmentedControl {
            let control = NSSegmentedControl(labels: ["Below Notch", "Last Position"], trackingMode: .selectOne,
                                             target: context.coordinator, action: #selector(Coordinator.choose(_:)))
            control.controlSize = .large
            control.segmentDistribution = .fillEqually
            control.setContentHuggingPriority(.defaultLow, for: .horizontal)
            control.setAccessibilityLabel("Position")
            return control
        }

        func updateNSView(_ control: NSSegmentedControl, context: Context) {
            context.coordinator.select = select
            let index = centered ? 0 : 1
            if control.selectedSegment != index { control.selectedSegment = index }
        }
    }
}

struct VoicePane: View {
    let model: SettingsModel
    @AppStorage("liveScrollNow") private var shorterPauses = false
    var body: some View {
        @Bindable var settings = model
        SpokenReplyCard(speaker: model.speaker, busy: model.busyWithTask)
        SettingsCard("Listening", icon: "mic") {
            SettingRow("Listen When the Composer Opens") {
                Toggle("Listen When the Composer Opens", isOn: $settings.listenOnOpen)
                    .labelsHidden().toggleStyle(.switch).help("Send a request after you pause speaking.")
            }
            Divider()
            SettingRow("Shorter Pauses") {
                Toggle("Shorter Pauses", isOn: $shorterPauses).labelsHidden().toggleStyle(.switch)
                    .help("Available when Wingsuit is idle and echo cancellation is active.")
            }
        }
        SettingsCard("Speech Recognition", icon: "waveform") {
            ForEach(Voice.Model.allCases) { voice in
                if voice != .nano { Divider() }
                let selected = model.voice == voice
                HStack(spacing: 14) {
                    Button { model.onVoice?(voice) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 17)).foregroundStyle(selected ? Color.accentColor : .secondary)
                            Text(voice.title).fontWeight(.semibold)
                            Text(voice == .nano ? "Faster Dictation" : "Higher Accuracy").font(.callout)
                            Spacer(minLength: 0)
                            Text(voice.size).font(.callout).monospacedDigit()
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).disabled(model.voiceBusy)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    if model.transferring == voice || (model.preparingMic && selected) {
                        // The download's share only on the model being downloaded: the microphone
                        // can get ready with its own model while a spare one downloads.
                        if model.transferring == voice, let fraction = model.voiceProgress {
                            ProgressView(value: fraction).frame(width: 88)
                        } else {
                            ProgressView().controlSize(.small).frame(width: 88)
                        }
                    } else if model.installed.contains(voice) {
                        StatusMark("Installed")
                    } else {
                        Button("Download", systemImage: "arrow.down.circle") { model.onDownload?(voice) }
                            .disabled(model.voiceBusy).accessibilityLabel("Download \(voice.title)")
                    }
                }.frame(minHeight: 40)
            }
            if let status = model.voiceLine { Text(status).textSelection(.enabled) }
        }
    }
}

private struct StatusMark: View {
    let title: String
    init(_ title: String) { self.title = title }
    var body: some View {
        Label(title, systemImage: "checkmark.circle.fill")
            .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.accentColor)
            .padding(.horizontal, 10).frame(height: 26)
            .background(Color.accentColor.opacity(0.085), in: Capsule())
    }
}

extension SettingsModel {
    /// Switching models must never reopen first-run setup.
    func beginAccessSetup(firstModel: Bool) -> Bool {
        guard firstModel, choice != nil, !reviewingAccess else { return false }
        permissionLine = nil
        reviewingAccess = true
        return true
    }

    var needsMacAccess: Bool {
        ControlGate.access(for: control, screenAllowed: screenAllowed, controlAllowed: controlAllowed).missingAccess != nil
    }

    func updatePermissions(screen: Bool, control: Bool, microphone: Bool) {
        guard screenAllowed != screen || controlAllowed != control || microphoneAllowed != microphone else { return }
        screenAllowed = screen
        controlAllowed = control
        microphoneAllowed = microphone
        permissionLine = nil
    }

    func continueSetup(chatOnly: Bool) {
        guard reviewingAccess, !busyWithTask else { return }
        if chatOnly, accessReview == .firstModel { onControl?(.off) }
        onContinueSetup?()
    }
}

struct PermissionsPane: View {
    @AppStorage(ScreenEyes.frontAppOnlyKey) private var frontAppOnly = false
    @State private var pendingMode: ControlSetting?
    let model: SettingsModel
    @AppStorage(Executor.protectedAppsKey) private var protectedApps = false
    var body: some View {
        let captures = model.accessReview == .captures
        SettingsCard(captures ? "" : "macOS Access", icon: "hand.raised", spacing: captures ? 12 : (model.reviewingAccess ? 6 : 13)) {
            if captures {
                ScreenScopeRow(frontAppOnly: $frontAppOnly).disabled(model.busyWithTask)
            } else {
                macAccess
            }
            Divider()
            cameraRow
            if model.reviewingAccess {
                Divider()
                CaptureFolderRow().disabled(model.busyWithTask)
            }
            if let status = model.permissionLine {
                Text(status).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear {
            if !Theme.standIn, model.choice != nil { model.markCaptureSetupShown() }
        }
        .task {
            // Refresh while System Settings is beside us, even if this window
            // never becomes key. Only a button press may trigger a request.
            guard let refresh = model.onRefreshPermissions else { return }
            while !Task.isCancelled {
                refresh()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        if model.reviewingAccess {
            let missing = !captures && model.needsMacAccess
            HStack(spacing: 14) {
                Text(missing ? "You can enable Mac access later in Settings → Permissions." :
                     "Optional · Change later in Settings → Permissions")
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button(missing ? "Use Chat Only" : "Continue") { model.continueSetup(chatOnly: missing) }
                    .buttonStyle(.borderedProminent).tint(Theme.cobalt).disabled(model.busyWithTask)
            }
        } else {
            advanced
        }
    }

    @ViewBuilder private var macAccess: some View {
        SettingRow("Action Mode", modePurpose) {
            Picker("Action Mode", selection: Binding(get: { model.control }, set: { newMode in
                guard model.control != newMode else { return }
                if model.busyWithTask { pendingMode = newMode } else { model.onControl?(newMode) }
            })) {
                Text("Active").tag(ControlSetting.active)
                Text("Preview Only").tag(ControlSetting.practice)
                Text("Chat Only").tag(ControlSetting.off)
            }
            .labelsHidden().pickerStyle(.menu).fixedSize()
            .help("Active can use your Mac. Preview shows proposed actions. Chat only answers without acting.")
            .confirmationDialog("Stop the current task and switch modes?", isPresented: Binding(
                get: { pendingMode != nil }, set: { if !$0 { pendingMode = nil } }
            ), titleVisibility: .visible, presenting: pendingMode) { mode in
                Button("Stop and Switch", role: .destructive) { model.onControl?(mode) }
                Button("Keep Working", role: .cancel) {}
            }
        }
        Divider()
        if model.reviewingAccess {
            ScreenScopeRow(frontAppOnly: $frontAppOnly).disabled(model.busyWithTask)
            Divider()
        }
        permission(.screen, model.control == .off
                   ? "Optional for visual questions."
                   : "Let Wingsuit see the screen area selected for capture.",
                   model.screenAllowed, model.onAllowScreen)
        if model.control.controlsMac || !model.reviewingAccess {
            Divider()
            permission(.control, "Allow clicks, typing and scrolling in the apps you choose.",
                       model.controlAllowed, model.onAllowControl)
        }
        Divider()
        permission(.microphone, "Optional. Dictate requests on this Mac, or type instead.",
                   model.microphoneAllowed, model.onAllowMicrophone)
    }

    @ViewBuilder private var cameraRow: some View {
        let consent = model.cameraConsent
        if let choice = model.choice, choice.isConfigured, !ModelVision.isBlind(choice) {
            let allowed = consent.granted == choice
            let pending = consent.pending == choice
            let unavailable = consent.restricted
            let recipient = CameraConsent.destination(choice)
            let summary = unavailable ? "Camera access is restricted on this Mac." :
                pending && consent.needsSystemSettings ? "Enable Wingsuit in macOS Camera settings for \(recipient)." :
                allowed ? "Allowed. \(recipient) can receive one photo per camera request." :
                "Send one photo per request without asking again.\n\(recipient)"
            SettingRow("Camera", summary) {
                if allowed {
                    Button("Ask Each Time") { consent.revoke() }
                        .help("Remove camera preapproval for this model.")
                } else if pending {
                    Button("Cancel") { consent.cancel() }
                } else {
                    Button("Allow") { model.onAllowCamera?(choice) }
                        .disabled(unavailable || model.busyWithTask)
                        .accessibilityLabel("Allow camera for \(recipient)")
                        .help(PrivacyPane.camera.directions)
                }
            }
        } else {
            SettingRow("Camera", "Choose a Main model with vision to use the camera.") { EmptyView() }
        }
    }

    private var modePurpose: String {
        switch model.control {
        case .active: "Work in your apps using clicks and keys."
        case .practice: "Screen Recording lets Wingsuit show proposed actions without performing them."
        case .off: "Chat with your model without controlling your Mac."
        }
    }

    @ViewBuilder private var advanced: some View {
        ScreenshotPrivacyCard().disabled(model.busyWithTask)
        SettingsCard("Protected Apps", icon: "exclamationmark.shield") {
            SettingRow("Work in Protected Apps", "Includes System Settings, installers and code editors. Password managers and password prompts stay off-limits.") {
                Toggle("", isOn: $protectedApps).labelsHidden()
                    .accessibilityLabel("Work in Protected Apps")
            }
        }
        TaskRecordingCard().disabled(model.busyWithTask)
    }

    private func permission(_ pane: PrivacyPane, _ caption: String, _ allowed: Bool, _ action: (() -> Void)?) -> some View {
        SettingRow(pane.title, caption) {
            HStack(spacing: 10) {
                if allowed { StatusMark(pane == .control ? "App Access" : "Allowed") }
                if !allowed || !model.reviewingAccess {
                    Button(allowed ? "Manage" : "Allow") { action?() }
                        .accessibilityLabel("\(allowed ? "Manage" : "Allow") \(pane.title)")
                        .help(pane.directions)
                }
            }
        }
    }
}

struct GeneralPane: View {
    @Bindable var model: SettingsModel
    @AppStorage("customInstructions") private var instructions = ""
    @AppStorage("closeTaskWindows") private var closeTaskWindows = true
    @AppStorage(PointerPace.key) private var pace: PointerPace = .fastest
    @State private var editing = false
    @State private var draft = ""
    @State private var skillError = false
    @FocusState private var focused: Bool

    var body: some View {
        UpdateRow()
        VStack(alignment: .leading, spacing: 14) {
            SettingRow("Show Wingsuit") {
                Picker("Show Wingsuit", selection: Binding(get: { model.shortcut }, set: { model.onShortcut?($0) })) {
                    ForEach(ComposerShortcut.allCases, id: \.self) { shortcut in
                        Text(shortcut.rawValue).tag(shortcut)
                    }
                }.labelsHidden().fixedSize().help("Show Wingsuit from any app")
            }
            if let notice = model.shortcutNotice {
                Text(notice).foregroundStyle(.secondary)
            }
            DisclosureGroup("Keyboard Shortcuts", isExpanded: $model.showingShortcuts) {
                ShortcutList().padding(.top, 10)
            }
            .fontWeight(.medium)
            Divider()
            SettingRow("Mouse Speed") {
                Picker("Mouse Speed", selection: $pace) {
                    ForEach(PointerPace.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().fixedSize()
            }
            Divider()
            SettingRow("Close Task Windows When Finished", "Only temporary tabs and windows. Drafts stay open.") {
                Toggle("Close Task Windows When Finished", isOn: $closeTaskWindows).labelsHidden()
            }
            Divider()
            MemoryRow(memory: OwnerMemory(besideHistory: URL.applicationSupportDirectory.appending(path: "Wingsuit/History.md")))
                .disabled(model.busyWithTask)
            Divider()
            SettingRow("Custom Instructions") {
                Button("Edit") { draft = instructions; editing = true }
            }
            if !instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(instructions).lineLimit(2).foregroundStyle(.secondary)
            }
            Divider()
            SettingRow("Personal Skills", "Optional .txt guides up to 8 KB each.") {
                Button("Open Folder") {
                    let folder = JobSkills.ownerFolder(besideHistory: History().file)
                    do {
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                               attributes: [.posixPermissions: 0o700])
                        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                            skillError = true
                            return
                        }
                        skillError = !NSWorkspace.shared.open(folder)
                    } catch { skillError = true }
                }
            }
            if skillError { Text("Couldn’t open the local Skills folder. Check its permissions.").foregroundStyle(.secondary) }
            if !model.control.controlsMac || !model.controlAllowed || !model.screenAllowed {
                Divider()
                SettingRow(model.control.controlsMac ? "Mac Access Needed" : "Mac Actions Paused") {
                    Button("Permissions") { model.open(.permissions) }
                }
            }
        }
        .padding(.horizontal, 4).padding(.vertical, 10)
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 16) {
                Text("Custom Instructions").font(.title2.bold())
                TextEditor(text: $draft)
                    .font(.body).scrollContentBackground(.hidden).focused($focused)
                    .frame(height: 158).padding(10)
                    .background(.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(.primary.opacity(0.12)))
                    .overlay(alignment: .topLeading) {
                        if draft.isEmpty {
                            Text("Use Ghostty for project work. Leave email drafts unsent.")
                                .foregroundStyle(.secondary).padding(.leading, 15).padding(.top, 10)
                                .allowsHitTesting(false).accessibilityHidden(true)
                        }
                    }
                    .accessibilityLabel("Custom Instructions")
                    .onChange(of: draft) { _, text in if text.count > 2000 { draft = String(text.prefix(2000)) } }
                HStack {
                    Text("Shared with your model. Keep secrets out.")
                    Spacer()
                    Text("\(draft.count) / 2000").monospacedDigit()
                }.foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        instructions = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                        editing = false
                    }.keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 520).onAppear { focused = true }
        }
    }
}

private struct ShortcutList: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            shortcut("Stop a Task from Any App", ["Esc", "Esc"])
            Divider()
            Text("While Wingsuit Is Active").font(.callout).foregroundStyle(.secondary)
            shortcut("Show Composer", ["⌘", "N"])
            shortcut("Talk", ["⌘", "D"])
            shortcut("Stop", ["⌘", "."])
            shortcut("Open Settings", ["⌘", ","])
            shortcut("Search Settings", ["⌘", "F"])
            shortcut("Close Window", ["⌘", "W"])
        }
    }


    private func shortcut(_ title: String, _ keys: [String]) -> some View {
        HStack(spacing: 5) {
            Text(title)
            Spacer()
            ForEach(keys.indices, id: \.self) { index in
                Text(keys[index])
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .frame(minWidth: 17).padding(.horizontal, 5).frame(height: 21)
                    .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.accentColor.opacity(0.18)))
            }
        }
        .accessibilityElement(children: .combine)
        .help(keys == ["Esc", "Esc"] ? "Press Escape twice within a second." : title)
    }
}

private struct UpdateRow: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 12) {
            if let icon = Wordmark.icon {
                Image(nsImage: icon)
                    .resizable().interpolation(.high).frame(width: 48, height: 48)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Wingsuit \(BuildInfo.version)").font(.title3).fontWeight(.semibold)
                Text(BuildInfo.subtitle).font(.callout).foregroundStyle(.secondary).help(BuildInfo.line)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            Button("Check for Updates") { Updates.shared.checkForUpdates(nil) }
                .fixedSize()
                .disabled(!Updates.isConfigured || !Updates.shared.canCheckForUpdates)
                .help(Updates.isConfigured ? "Check for a new version of Wingsuit."
                                           : "Updates are unavailable in this build.")
        }
        .padding(16)
        .background(SettingsInk.card(scheme), in: RoundedRectangle(cornerRadius: 14))
    }
}

extension SettingsModel {
    func chooseOpening(centered newValue: Bool) {
        if newValue != centered { onCenter?(newValue) }
        else if newValue { onCenterNow?() }
    }
}
