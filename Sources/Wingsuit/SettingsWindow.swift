import AppKit
import SwiftUI

enum ComposerStyle: String, CaseIterable {
    case bar = "Winged bar", notch = "Notch", mic = "Winged mic"

    /// Keep the original values for saved choices and older tool calls.
    static let displayOrder: [Self] = [.mic, .bar, .notch]
    var title: String {
        switch self {
        case .mic: "Mic"
        case .bar: "Bar"
        case .notch: "Notch"
        }
    }

    init(compact: Bool, notch: Bool) {
        // A compact choice from older versions takes precedence over the separate notch flag.
        self = compact ? .mic : notch ? .notch : .bar
    }

    @MainActor static var current: Self { .init(compact: WingedLayout.compact, notch: NotchMode.isOn) }
}

@MainActor
@Observable
final class SettingsModel {
    var page: SettingsPage = .general
    var showingShortcuts = false
    var search = ""
    var art: WingArt?
    let attach = AttachModel()
    let speaker = SpokenReplies()
    var choice: ModelChoice? {
        didSet {
            if choice != oldValue { fastChoice = choice.flatMap { FastModel.selected(for: $0) } }
        }
    }
    var fastChoice: ModelChoice?
    var lastUsage = ModelUsage()
    var busyWithTask = false
    var style = ComposerStyle.current
    var hasNotch = true
    var centered = UserDefaults.standard.bool(forKey: CapsuleController.centredSetting)
    var control: ControlSetting
    var shortcut: ComposerShortcut
    var shortcutNotice: String?
    var onShortcut: ((ComposerShortcut) -> Void)?
    var screenAllowed = false
    var microphoneAllowed = false
    let cameraConsent: CameraConsent
    /// Asks macOS for the camera, or opens its page in System Settings when it was refused.
    var onAllowCamera: (() -> Void)?
    var controlAllowed = false
    var permissionLine: String?
    enum AccessReview { case firstModel, captures }
    var accessReview: AccessReview?
    var reviewingAccess: Bool {
        get { accessReview != nil }
        set { accessReview = newValue ? .firstModel : nil }
    }
    var onRefreshPermissions: (() -> Void)?
    var onContinueSetup: (() -> Void)?
    var onSetupClosed: (() -> Void)?
    private let defaults: UserDefaults
    private static let capturesShown = "captureSetupShown"

    /// Older installs already have a Main model and skip first-time setup.
    /// Showing these controls is recorded separately from either permission.
    func beginCaptureReview(for main: ModelChoice) -> Bool {
        guard !reviewingAccess, control.controlsMac, !busyWithTask,
              !defaults.bool(forKey: Self.capturesShown), !cameraConsent.isSet,
              defaults.object(forKey: LocalScreenshot.Consent.key) == nil,
              defaults.object(forKey: LocalScreenshot.ChosenFolder.key) == nil else { return false }
        choice = main
        permissionLine = nil
        accessReview = .captures
        return true
    }

    func markCaptureSetupShown() {
        defaults.set(true, forKey: Self.capturesShown)
    }
    var listenOnOpen: Bool {
        didSet { defaults.set(listenOnOpen, forKey: "listenOnOpen") }
    }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        cameraConsent = CameraConsent(defaults: defaults)
        control = ControlGate.savedSetting(in: defaults)
        shortcut = defaults.string(forKey: ComposerShortcut.key).flatMap(ComposerShortcut.init(rawValue:)) ?? .none
        listenOnOpen = defaults.bool(forKey: "listenOnOpen")
    }
    var voice = Voice.model
    var installed = Set<Voice.Model>()
    var voiceLine: String?
    var transferring: Voice.Model?
    var preparingMic = false
    var voiceProgress: Double?
    var voiceBusy: Bool { transferring != nil || preparingMic }
    /// The microphone waits only for its own model: a spare model downloading does not hold it up.
    var micWaiting: Bool { transferring == Voice.model || preparingMic }
    var selectedChatID: Int?
    var sections: [History.Section] = [] {
        didSet {
            if let selectedChatID, !sections.contains(where: { $0.id == selectedChatID }) {
                self.selectedChatID = nil
            }
        }
    }
    var selectedChat: History.Section? {
        guard let selectedChatID else { return nil }
        return sections.first { $0.id == selectedChatID }
    }
    var historyProblem: String?
    var onForget: (() -> Void)?
    var onNewChat: (() -> Void)?
    var onStyle: ((ComposerStyle) -> Void)?
    var onCenter: ((Bool) -> Void)?
    var onCenterNow: (() -> Void)?
    var onMove: ((ComposerMove) -> Bool)?
    var onControl: ((ControlSetting) -> Void)?
    var onVoice: ((Voice.Model) -> Void)?
    var onDownload: ((Voice.Model) -> Void)?
    var onAllowScreen: (() -> Void)?
    var onAllowMicrophone: (() -> Void)?
    var onAllowControl: (() -> Void)?
    var taskRecords: [TaskRecord] = []
    var onResumeTask: ((UUID) -> Void)?
    var onPauseTask: (() -> Void)?
    var onShowHistory: (() -> Void)?
    var onClearHistory: (() -> Void)?
    var onDeleteChat: ((History.Section) -> Bool)?
    var onRenameChat: ((History.Section, String) -> Bool)?

    func open(_ destination: SettingsPage) {
        if destination == .general && !search.isEmpty && SettingsPage.shortcutSearch(search) {
            showingShortcuts = true
        }
        search = ""
        selectedChatID = nil
        page = destination
    }
}

enum SettingsPage: String, CaseIterable, Identifiable {
    case general = "General", wings = "Appearance"
    case models = "Models", voice = "Voice", history = "Chats"
    case permissions = "Permissions"
    var id: String { rawValue }

    /// Old shortcuts pointing at About still land on the version and updater.
    static func destination(_ name: String?) -> Self? {
        guard let name else { return nil }
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if ["about", "updates", "software update", "shortcuts", "keyboard shortcuts"].contains(label) { return .general }
        return allCases.first { $0.rawValue.lowercased() == label }
    }

    var icon: String {
        switch self {
        case .wings: "paintpalette"
        case .general: "gearshape"
        case .models: "cpu"
        case .voice: "waveform"
        case .permissions: "hand.raised"
        case .history: "bubble.left.and.bubble.right"
        }
    }

    private static let shortcutTerms = "shortcuts keys keyboard commands stop escape talk composer"
    static func shortcutSearch(_ query: String) -> Bool {
        query.split(whereSeparator: \.isWhitespace).allSatisfy { shortcutTerms.localizedStandardContains(String($0)) }
    }
    var keywords: String {
        switch self {
        case .wings: "wings appearance style placement below notch composer bar compact microphone mic position center return location when it opens open last"
        case .general: "about version build sparkle updates software release commit custom instructions memory skills preferences workflow mouse cursor pointer speed click pace hotkey show wingsuit ghostty terminal iterm close task windows " + Self.shortcutTerms
        case .models: "assistant change choose server on device local fast driver ollama lm studio anthropic claude openai gpt google gemini meta muse spark wonder ember api key keychain"
        case .voice: "speak spoken replies read aloud speed transcription transcribe dictation names terms words vocabulary spelling save dictations nano 2b voice model download recording automatic start listen listening on open kokoro heart playback macos premium enhanced michael pocket supertonic elevenlabs meta muse openai realtime"
        case .permissions: "access task replay screen recording microphone mic camera photo privacy save screenshots recordings folder captures location accessibility computer control system app protection override"
        case .history: "history chat conversation requests messages activity memory clear delete forget start new fresh context reset sort filter title date"
        }
    }
    func matches(_ query: String) -> Bool {
        let text = rawValue + " " + keywords
        return query.split(whereSeparator: \.isWhitespace).allSatisfy { text.localizedStandardContains(String($0)) }
    }
}

/// The engraved wordmark that heads the Settings sidebar, in its own colours: the pale engraving
/// of design/wordmark/engraved.png lifted off its flat cobalt ground, so it sits on the sidebar's
/// cobalt as drawn (Resources/wordmark.png, made once from that file). Found the same way as the
/// wing artwork, in a built app and in a run from the build folder.
@MainActor
enum Wordmark {
    static let icon = NSImage(contentsOf: WingArt.resourceDirectory().appendingPathComponent("AppIcon.icns"))
    static let image: NSImage? = NSImage(contentsOf: WingArt.resourceDirectory().appendingPathComponent("wordmark.png"))
}

/// A normal main window, independent of the floating composer and its flight.
@MainActor
final class SettingsWindow: NSObject, NSWindowDelegate {
    let model = SettingsModel()
    private var window: NSWindow?
    private var compactSetup = false
    var isKey: Bool { window?.isKeyWindow == true }
    var frame: CGRect {
        guard let window, window.isVisible, !window.isMiniaturized else { return .zero }
        return window.frame
    }
    /// The pages that stay the owner's: what Wingsuit may do, which model does it, what it hears
    /// and what it remembers.
    static let ownersPages: Set<SettingsPage> = [.models, .voice, .history, .permissions]
    static let sidebarWidth: CGFloat = 214
    /// Where the window is and whether the page showing is one of the owner's, while it shows.
    var spot: (frame: CGRect, number: Int, ownersPage: Bool)? {
        guard let window, window.isVisible, !window.isMiniaturized else { return nil }
        return (window.frame, window.windowNumber, Self.ownersPages.contains(model.page))
    }
    func show(_ page: SettingsPage? = nil) {
        model.open(model.reviewingAccess ? .permissions : page ?? model.page)
        let panel: NSWindow
        let compact = model.accessReview == .captures
        if compact != compactSetup {
            window?.orderOut(nil)
            window?.contentView = nil
            window = nil
            compactSetup = compact
        }
        if let window {
            panel = window
        } else {
            panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            panel.title = "Wingsuit Settings"
            panel.titleVisibility = .hidden
            panel.titlebarAppearsTransparent = true
            panel.isMovableByWindowBackground = true
            panel.isReleasedWhenClosed = false
            panel.collectionBehavior = [.moveToActiveSpace, .fullScreenNone]
            panel.delegate = self
            if compact {
                // Never overwrite the owner's saved Settings dimensions.
                panel.setContentSize(CGSize(width: 660, height: 400))
                panel.contentMinSize = CGSize(width: 660, height: 360)
                panel.center()
            } else {
                panel.contentMinSize = CGSize(width: 845, height: 554)
                panel.setFrameAutosaveName("WingsuitSettings")
                if !panel.setFrameUsingName("WingsuitSettings") { panel.center() }
            }
            window = panel
        }
        if panel.contentView as? NSHostingView<SettingsRoot> == nil {
            let root = NSHostingView(rootView: SettingsRoot(model: model))
            root.sizingOptions = []
            root.autoresizingMask = [.width, .height]
            panel.contentView = root
        }
        if panel.isMiniaturized { panel.deminiaturize(nil) }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
    func close() { window?.performClose(nil) }
    func windowWillClose(_ notification: Notification) {
        model.attach.cancel()
        model.sections = []
        model.search = ""
        window?.contentView = nil
        if model.reviewingAccess {
            model.reviewingAccess = false
            model.onSetupClosed?()
        } else if NSApp.isActive {
            NSApp.deactivate()
        }
    }
}

struct SettingsRoot: View {
    @Bindable var model: SettingsModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let accent = WingPalette.accent
        HStack(spacing: 0) {
            if !model.reviewingAccess {
                sidebar.frame(width: SettingsWindow.sidebarWidth)
                Divider()
            }
            VStack(alignment: .leading, spacing: model.reviewingAccess ? 12 : 18) {
                HStack(spacing: 11) {
                    Image(systemName: model.accessReview == .captures ? "camera.fill" : model.page.icon)
                        .font(.system(size: 17, weight: .medium))
                        .frame(width: 35, height: 35)
                        .foregroundStyle(.white)
                        .background(LinearGradient(colors: [Color(red: 0.36, green: 0.44, blue: 1), Theme.cobalt],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                                    in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityHidden(true)
                    Text(model.accessReview == .captures ? "Camera and Screenshots" :
                        model.reviewingAccess ? "Set Up Wingsuit" : model.page.rawValue)
                        .font(.system(size: model.accessReview == .captures ? 22 : 26, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                }.padding(.horizontal, 28)
                if model.page == .history {
                    SettingsHistory(model: model).padding(.horizontal, 28).padding(.bottom, 24)
                } else {
                    ScrollView {
                        VStack(spacing: model.reviewingAccess ? 12 : 18) {
                            switch model.page {
                            case .models: SettingsModels(model: model, attach: model.attach)
                            case .wings:
                                WingsPane(model: model)
                            case .general: GeneralPane(model: model)
                            case .voice: VoicePane(model: model)
                            case .permissions: PermissionsPane(model: model)
                            case .history: EmptyView()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 28).padding(.bottom, 28)
                    }
                    .id(model.page)
                }
            }
            .frame(maxWidth: model.reviewingAccess ? 660 : .infinity, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            .padding(.top, model.reviewingAccess ? 28 : 41)
            .foregroundStyle(SettingsInk.text(scheme))
            .buttonStyle(SettingsAction())
        }
        .background(SettingsInk.page(scheme))
        .tint(accent).accentColor(accent)
        .ignoresSafeArea()
    }

    private var sidebar: some View {
        let matches = SettingsPage.allCases.filter { $0.matches(model.search) }
        return VStack(alignment: .leading, spacing: 0) {
            Group {
                if let image = Wordmark.image {
                    // In its own colours: the engraved lavender the owner picked, not a flat shape.
                    Image(nsImage: image).renderingMode(.original)
                        .resizable().interpolation(.high).scaledToFit()
                        .accessibilityLabel("Wingsuit")
                } else {
                    Text("Wingsuit").font(.system(size: 22, weight: .bold, design: .rounded))
                }
            }
            .frame(width: 186, height: 62).frame(maxWidth: .infinity)
            .padding(.top, 38).padding(.bottom, 14)
            SettingsSearch(prompt: "Search", text: $model.search, sidebar: true) {
                if let first = matches.first { model.open(first) }
            }
            .padding(.horizontal, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(matches.enumerated()), id: \.element) { index, page in
                        if index > 0 && model.search.isEmpty && page == .models {
                            Rectangle().fill(.white.opacity(0.22)).frame(height: 1)
                                .padding(.vertical, 9).padding(.horizontal, 10)
                                .accessibilityHidden(true)
                        }
                        let chosen = page == model.page
                        Button { model.open(page) } label: {
                            HStack(spacing: 9) {
                                Image(systemName: page.icon).frame(width: 21).font(.system(size: 13, weight: .semibold))
                                Text(page.rawValue).font(.system(size: 13, weight: chosen ? .semibold : .medium))
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10).frame(height: 34)
                            .foregroundStyle(chosen ? WingPalette.color : .white)
                            .background(chosen ? .white.opacity(0.95) : .clear, in: RoundedRectangle(cornerRadius: 10))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).accessibilityAddTraits(chosen ? .isSelected : [])
                    }
                    if matches.isEmpty { Text("No matching settings").font(.callout).padding(16) }
                }.padding(.horizontal, 12).padding(.vertical, 16)
            }
            .scrollIndicators(.hidden)
        }
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .foregroundStyle(.white).tint(.white)
        .background(LinearGradient(colors: [Color(red: 0.21, green: 0.29, blue: 0.94), Theme.cobalt,
                                          Color(red: 0.06, green: 0.08, blue: 0.36)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing))
        .environment(\.colorScheme, .dark)
    }

}

struct SettingsCard<Content: View>: View {
    let title: String
    let icon: String
    let reload: (() -> Void)?
    let reloading: Bool
    let spacing: CGFloat
    let content: Content
    @Environment(\.colorScheme) private var scheme
    init(_ title: String, icon: String, reload: (() -> Void)? = nil, reloading: Bool = false, spacing: CGFloat = 13,
         @ViewBuilder content: () -> Content) {
        self.reload = reload
        self.reloading = reloading
        self.spacing = spacing
        self.title = title
        self.icon = icon
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            if !title.isEmpty { header }
            content
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(SettingsInk.card(scheme), in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).stroke(Color.accentColor.opacity(0.15), lineWidth: 1) }
        .shadow(color: .black.opacity(0.025), radius: 3, y: 2)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.accentColor).frame(width: 19)
                .accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if let reload {
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise", action: reload)
                    .help("Refresh local models").disabled(reloading)
            }
        }
    }
}
