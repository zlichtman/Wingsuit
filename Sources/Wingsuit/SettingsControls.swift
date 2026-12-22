import AppKit
import SwiftUI

struct ScreenScopeRow: View {
    @Binding var frontAppOnly: Bool

    var body: some View {
        SettingRow("Screen Sharing", frontAppOnly ? "Only the active app is visible." : "Other apps may be visible.") {
            Picker("Capture", selection: $frontAppOnly) {
                Text("Full Display").tag(false)
                Text("Front App Only").tag(true)
            }
            .labelsHidden().pickerStyle(.segmented)
        }
        .help("Full display can include other apps. Front app only follows the active app.")
    }
}

struct CaptureFolderRow: View {
    @AppStorage(LocalScreenshot.ChosenFolder.key) private var stored: Data?
    @AppStorage(LocalScreenshot.Consent.key) private var consent: Data?
    @AppStorage(ScreenEyes.frontAppOnlyKey) private var frontAppOnly = false
    @State private var problem = false

    var body: some View {
        let chosen = stored.flatMap { try? JSONDecoder().decode(LocalScreenshot.ChosenFolder.self, from: $0) }
        let path = chosen?.displayPath ?? (stored == nil ? LocalScreenshot.Destination.pictures.label : "Choose Folder")
        let destination = chosen?.url ?? LocalScreenshot.Destination.pictures.folder
        let allowed = consent != nil && !Theme.standIn && LocalScreenshot.Consent.matching(destination) != nil
        let hint = allowed ? "Saves here without asking. Clips still ask." :
            "Skip approval for this folder. Always ask for clips."
        SettingRow("Screenshots", problem || (consent != nil && !allowed) ? "Check the folder and allow screenshots again." : hint) {
            HStack(spacing: 8) {
                Button(action: choose) {
                    Label {
                        Text(verbatim: path).lineLimit(1).truncationMode(.middle)
                    } icon: {
                        Image(systemName: "folder")
                    }
                }
                .frame(maxWidth: 160, alignment: .trailing)
                .accessibilityLabel("Choose capture folder").accessibilityValue(path)
                .help(path)
                if stored != nil {
                    Button("Reset", systemImage: "arrow.counterclockwise") {
                        consent = nil
                        stored = nil
                        problem = false
                    }
                    .labelStyle(.iconOnly).help("Reset to Pictures/Wingsuit and ask each time")
                }
                if allowed {
                    Button("Ask Each Time") { consent = nil }.fixedSize()
                        .accessibilityLabel("Ask before saving screenshots")
                } else {
                    Button("Allow") {
                        guard !Theme.standIn, stored == nil || chosen != nil,
                              let grant = LocalScreenshot.Consent(for: chosen.map(LocalScreenshot.Destination.chosen) ?? .pictures,
                                                                  frontAppOnly: frontAppOnly),
                              let data = try? JSONEncoder().encode(grant) else { problem = true; return }
                        consent = data
                        problem = false
                    }
                    .fixedSize().disabled(stored != nil && chosen == nil)
                    .accessibilityLabel("Allow saving screenshots to \(path) without asking")
                }
            }
        }
        .onChange(of: frontAppOnly) { consent = nil }
    }

    private func choose() {
        guard !Theme.standIn else { return }
        let panel = NSOpenPanel()
        panel.title = "Save Screenshots & Recordings To"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let folder = LocalScreenshot.ChosenFolder(url),
              let data = try? JSONEncoder().encode(folder) else { problem = true; return }
        consent = nil
        stored = data
        problem = false
    }
}

struct ScreenshotPrivacyCard: View {
    @AppStorage(ScreenEyes.frontAppOnlyKey) private var frontAppOnly = false

    @AppStorage(ScreenChanges.enabledKey) private var watchChanges = false
    @AppStorage(LocalScreenReader.enabledKey) private var readLabels = false

    var body: some View {
        SettingsCard("Screen Capture", icon: "rectangle.on.rectangle") {
            ScreenScopeRow(frontAppOnly: $frontAppOnly)
            Divider()
            CaptureFolderRow()
            Divider()
            if frontAppOnly {
                SettingRow("Read Text with Apple Vision") {
                    Toggle("Read Text with Apple Vision", isOn: $readLabels).labelsHidden().toggleStyle(.switch)
                }
                    .help("When a local model needs more labels, read visible text on this Mac.")
            } else {
                SettingRow("Detect Screen Changes") {
                    Toggle("Detect Screen Changes", isOn: $watchChanges).labelsHidden().toggleStyle(.switch)
                }
                    .help("For local tasks, wait for screen motion to settle before taking the next screenshot.")
            }
        }
    }
}

/// Shared surfaces for panes, text entry and chat cards, including dark mode.
enum SettingsInk {
    static func page(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.095, green: 0.10, blue: 0.16) : Color(red: 0.948, green: 0.955, blue: 0.992)
    }
    static func card(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.143, green: 0.151, blue: 0.222) : .white.opacity(0.96)
    }
    static func text(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.895, green: 0.91, blue: 1) : Color(red: 0.103, green: 0.13, blue: 0.26)
    }
}

struct SettingsSearch: View {
    let prompt: String
    @Binding var text: String
    var sidebar = false
    var submit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        let ink: Color = sidebar ? .white : .primary
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(ink.opacity(0.72))
                .accessibilityHidden(true)
            TextField("", text: $text, prompt: Text(prompt).foregroundColor(ink.opacity(0.7)))
                .textFieldStyle(.plain).focused($focused)
                .accessibilityLabel(prompt)
                .onSubmit { submit(); if sidebar { focused = false } }
                .onExitCommand {
                    if text.isEmpty { focused = false } else { text = "" }
                }
            if !text.isEmpty {
                Button { text = ""; focused = true } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(ink.opacity(0.76))
                }.buttonStyle(.plain).accessibilityLabel("Clear search")
            } else if sidebar && !focused {
                Text("⌘F").font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.83))
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 12).frame(height: 34)
        .background(sidebar ? .black.opacity(0.16) : Color.accentColor.opacity(0.075), in: Capsule())
        .overlay(Capsule().strokeBorder(sidebar ? .white.opacity(focused ? 0.8 : 0.22) :
                Color.accentColor.opacity(focused ? 0.8 : 0.18), lineWidth: 1))
        .contentShape(Capsule())
        .onTapGesture { focused = true }
        .background {
            if sidebar {
                Button { focused = true } label: { EmptyView() }
                    .keyboardShortcut("f", modifiers: .command)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
            }
        }
    }
}

struct SettingsAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        let ink: Color = configuration.role == .destructive ? .red : Color.accentColor
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(ink)
            .padding(.horizontal, 11).frame(minHeight: 28)
            .background(ink.opacity(configuration.isPressed ? 0.2 : 0.09), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(ink.opacity(0.14)) }
            .opacity(enabled ? 1 : 0.55)
            .contentShape(Rectangle())
    }
}
