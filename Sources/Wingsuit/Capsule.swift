import AppKit
import SwiftUI
import WingsuitKernel

/// What the winged composer shows: the text box with a wing at each end, or the first-launch
/// step where a model is attached, with an optional notice beneath. The model's answers
/// are not drawn here: they are notes beside the work (`Canvas.say`).
@MainActor
@Observable
final class CapsuleModel {
    enum Mode {
        case compose
        /// Choosing the model. Shown on first launch, and again whenever the owner asks.
        case attach
    }

    var mode: Mode = .compose
    /// Only keyboard edits can be submitted by the editor. A recognition
    /// preview (including a possible approval) never becomes its value.
    var text = ""
    var dictation = "" {
        didSet { if oldValue.isEmpty && !dictation.isEmpty { prepareCaption() } }
    }
    var listening = false {
        didSet {
            if listening { prepareCaption() }
            else {
                inputWave = InputWave()
                dictation = ""
            }
        }
    }
    var visible = false
    /// Whether the text field should take the keyboard when the panel opens.
    var wantsFocus = true
    /// Only the app can present access requests. A model message cannot
    /// acquire the styling, button handler or identity of an earlier card.
    enum Access: Equatable {
        case screen, microphone, control(bundleID: String, name: String), permissions
        var title: String {
            switch self {
            case .screen: "Screen Recording"
            case .microphone: "Microphone"
            case .control: "Computer Control"
            case .permissions: "Mac permissions"
            }
        }
        var symbol: String {
            switch self {
            case .screen: "display"
            case .microphone: "mic"
            case .control: "cursorarrow.click"
            case .permissions: "lock.shield"
            }
        }
    }
    private(set) var access: Access?
    private var accessID: UUID?

    func presentAccess(_ kind: Access, message: String, button: String, action: @escaping () -> Void) {
        guard approvalID == nil, !awaitingInformation else { return }
        let id = UUID()
        notice = message
        accessID = id
        access = kind
        noticeNeedsClick = false
        noticeButton = button
        noticeSecondButton = "No"
        onNoticeButton = { [weak self] in
            guard let self, accessID == id, visible, mode == .compose else { return }
            action()
        }
        onNoticeSecondButton = { [weak self] in
            guard let self, accessID == id else { return }
            dismissAccess()
        }
    }

    func dismissAccess() {
        if access != nil { notice = nil }
    }

    var decisionVisible: Bool {
        mode == .compose && notice != nil && (access != nil || noticeNeedsClick || awaitingInformation)
    }

    /// A close on an outgoing card must never dismiss its replacement, even if the words match.
    private(set) var noticeID = UUID()
    func closeNotice(_ id: UUID) {
        guard id == noticeID, visible, mode == .compose, notice != nil else { return }
        if decisionVisible || approvalID != nil {
            // Complete the waiting continuation through the same path as No or Skip.
            onNoticeSecondButton?()
            return
        }
        notice = nil
        noticeButton = nil
        noticeSecondButton = nil
        onNoticeButton = nil
        onNoticeSecondButton = nil
    }

    /// A problem, confirmation or question under the composer.
    var notice: String? {
        didSet {
            noticeID = UUID()
            if access != nil {
                access = nil
                accessID = nil
                noticeButton = nil
                noticeSecondButton = nil
                onNoticeButton = nil
                onNoticeSecondButton = nil
            }
            if notice != nil { prepareCaption() }
        }
    }
    /// A button beside the notice, for the one thing the owner may need to do.
    var noticeButton: String?
    var onNoticeButton: (() -> Void)?
    /// A second, quieter button: the "no" of a question.
    var noticeSecondButton: String?
    var onNoticeSecondButton: (() -> Void)?
    /// The notice asks the owner to approve an action. Its buttons then take only a deliberate
    /// click: none in the first 400 ms after the question appears, and never a key (Return, Space,
    /// a held key repeating) or an event Wingsuit posted itself.
    var noticeNeedsClick = false
    /// Each presentation starts its own click delay, even for two identical commands.
    private(set) var approvalID: UUID?
    private(set) var terminalNotice = false
    var canSpeakApproval = false
    var rememberCamera: (() -> Void)?
    private var reviewQuestion: String?

    var displayedReview: UUID? {
        guard visible, mode == .compose, noticeNeedsClick,
              let reviewQuestion, notice?.utf8.elementsEqual(reviewQuestion.utf8) == true else { return nil }
        return approvalID
    }

    func presentApproval(_ approval: Approval, answer: @escaping (Bool) -> Void) {
        let id = UUID()
        approvalID = id
        rememberCamera = nil
        reviewQuestion = approval.question
        terminalNotice = approval.kind == .terminal
        mode = .compose
        notice = approval.question
        noticeNeedsClick = true
        noticeButton = approval.verb
        noticeSecondButton = "No"
        onNoticeButton = { [weak self] in
            guard let self, self.approvalID == id, self.visible, self.mode == .compose,
                  self.noticeNeedsClick, self.noticeButton == approval.verb,
                  self.notice?.utf8.elementsEqual(approval.question.utf8) == true else { return }
            answer(true)
        }
        onNoticeSecondButton = { [weak self] in
            guard self?.approvalID == id else { return }
            answer(false)
        }
    }

    func dismissApproval() {
        approvalID = nil
        rememberCamera = nil
        reviewQuestion = nil
        canSpeakApproval = false
        terminalNotice = false
        notice = nil
        noticeButton = nil
        noticeSecondButton = nil
        onNoticeButton = nil
        onNoticeSecondButton = nil
        noticeNeedsClick = false
    }

    var questionSource = "Model question"
    var awaitingInformation = false {
        didSet { if awaitingInformation { prepareCaption() } }
    }
    /// The panel the composer is drawn in, so an approval can tell a click made in it from
    /// anything else that presses its buttons.
    @ObservationIgnored weak var window: NSWindow?
    /// What Wingsuit is doing right now ("Opening Safari…"). Shown under the bar only when it is
    /// slow or blocked (`WingMood.statusLine`); the wings and the round button show the rest.
    var status: String? {
        didSet { if status != oldValue { statusChanged() } }
    }
    /// When `status` last changed, so a step that runs long can say what it is doing.
    @ObservationIgnored private(set) var statusSince = Date()
    /// Counted up when a status has run long enough to be shown, so the line is drawn again.
    private(set) var statusTick = 0
    @ObservationIgnored private var statusTimer: Task<Void, Never>?
    let attach = AttachModel()

    /// What Wingsuit is doing, as the wings and the round button show it, the same in every
    /// style. Set by the app (`setMood`); the wings on the notch get the same value.
    private(set) var mood: WingMood = .idle
    /// The wings' motion through the moods, a pure function of time (`CACurrentMediaTime`).
    private(set) var moodClock = MoodClock()
    /// Whether the wings are still moving, so the bar's wings need fresh frames.
    private(set) var moodMoving = false
    @ObservationIgnored private var moodSettle: Task<Void, Never>?

    // The wings on the two ends of the composer.
    var art: WingArt?
    /// False while the wings are in the Dock icon or in flight.
    var wingsShown = false
    /// The rendered angle includes the short action kick, which isn't part of MoodClock.
    /// Recording it must not cause another SwiftUI update.
    @ObservationIgnored fileprivate var displayedMotion: (lift: CGFloat, tilt: CGFloat)?
    fileprivate var departure: (pose: WingPose, width: CGFloat)?

    fileprivate func wingMotion(at time: Double, kick: CGFloat) -> (lift: CGFloat, tilt: CGFloat) {
        if let departure { return (departure.pose.lift - WingedLayout.lift, departure.pose.tilt) }
        var value = dragging ? (lift: CGFloat(0), tilt: CGFloat(0)) : moodClock.motion(at: time)
        value.lift += kick
        if wingsShown && visible { displayedMotion = value }
        return value
    }
    /// Count this up for one quick wingbeat.
    var beat = 0
    /// True while the owner is carrying the bar somewhere: the wings flap.
    var dragging = false
    /// Moving the bar: called as the pointer moves, then once with `true` when it is let go.
    var onDrag: ((_ ended: Bool) -> Void)?

    /// True while an answer is being written or a task is running. The round button is Stop then.
    var working = false {
        didSet { if working && !oldValue { prepareCaption() } }
    }
    /// Supplied by the active model request. Never inferred from the text of a status.
    var activeRole: ActiveModelRole? {
        didSet { if oldValue != activeRole { roleSince = Date() } }
    }
    @ObservationIgnored private(set) var roleSince = Date()
    /// A wider caption can extend to one side of the microphone at a display edge.
    fileprivate(set) var pillOffset: CGFloat = 0
    fileprivate(set) var captionSpace: CGFloat?
    var speaking = false
    var playing = false
    private(set) var inputWave = InputWave()

    func receiveLevel(_ level: Float) {
        guard liveMic, level > 0 || inputWave.active else { return }
        inputWave.append(level)
    }

    var onTyping: (() -> Void)?
    var editingText: Binding<String> {
        Binding(get: { self.text }, set: { value in
            if self.text != value {
                self.onTyping?()
                self.dictation = ""
            }
            self.text = value
        })
    }
    var onSubmit: ((String) -> Void)?
    var onMicrophone: ((Bool) -> Void)?
    var onStop: (() -> Void)?
    /// Esc.
    var onClose: (() -> Void)?
    /// The X: put Wingsuit away.
    var onDismiss: (() -> Void)?
    var onResize: ((CGSize) -> Void)?
    var onSettings: (() -> Void)?
    var onPermissions: (() -> Void)?

    /// Requested and live are separate. A cold start can take a moment.
    var startingMic = false
    var liveMic: Bool { listening && !startingMic }
    /// Download progress or an actionable hint. Normal startup stays in the button.
    var voiceStatus: String? {
        didSet { if voiceStatus != nil { prepareCaption() } }
    }
    /// Just the wings and the microphone, no text box.
    var compact = WingedLayout.compact

    /// Put live words where the owner would type them. Only Mic lacks an
    /// editor outside questions. Don't cover a keyboard draft or a decision.
    enum TranscriptPlacement { case hidden, field, underMic, caption }
    var transcriptPlacement: TranscriptPlacement {
        guard listening, !dictation.isEmpty else { return .hidden }
        if text.isEmpty && (!compact || awaitingInformation) { return .field }
        // Never reflow, scroll or remount an approval when a partial arrives.
        return decisionVisible ? .underMic : .caption
    }

    fileprivate var hasCaption: Bool {
        notice != nil || transcriptPlacement == .caption || statusLine != nil || readout == .below
    }

    /// A notice can be followed by a move in the same turn, before SwiftUI measures it.
    /// Reserve its width now. Let the measured content shrink the panel after it disappears.
    @ObservationIgnored fileprivate var reserveWidth: ((CGFloat) -> Void)?
    private func prepareCaption() {
        if compact { reserveWidth?(panelWidth) }
    }

    /// The idle mic is narrower than the text beneath it. Give SwiftUI and its borderless
    /// window the same width even while a hidden panel is changing style or opening.
    var panelWidth: CGFloat {
        if let departure { return departure.width }
        let idle = WingedLayout.panelSize(compact: compact).width
        guard compact, mode == .attach || awaitingInformation || hasCaption else { return idle }
        return max(idle, CapsuleView.width + WingedLayout.padding * 2)
    }
}

/// The sizes that the drawn composer and the flight both follow, so the wings land exactly where
/// the composer shows them.
enum WingedLayout {
    /// One bar: the text box, with the round microphone button set into its right end. In the
    /// compact size, only the microphone.
    static let height: CGFloat = 46
    static func pillSize(compact: Bool) -> CGSize {
        CGSize(width: compact ? height : 336, height: height)
    }
    /// Just the wings and the microphone. Saved; set before the panel is drawn.
    static var compact: Bool {
        get { UserDefaults.standard.bool(forKey: "compact") }
        set { UserDefaults.standard.set(newValue, forKey: "compact") }
    }
    static let buttonSize: CGFloat = 32
    static let wingHeight: CGFloat = 52
    /// How far each wing's root reaches in under the end of the bar. The wings are drawn behind
    /// the glass, as the flying pair passes behind it, so nothing changes order as they land.
    static let tuck: CGFloat = 3
    /// The wings rise above the bar; this much room is kept for them over it.
    static let headroom: CGFloat = 18
    /// Room either side of the bar for the wings, lifted or not.
    static let wingRoom: CGFloat = 56
    static let padding: CGFloat = 16
    static let spacing: CGFloat = 6
    /// Reserved for dictation under the mic or hover controls under the full bar.
    static let tabRoom: CGFloat = 26
    static let inlineFont = Font.system(size: 16)
    static let captionFont = Font.system(size: 14, weight: .medium)
    /// How the wings are held on the composer: a little below the drawn position.
    static let lift: CGFloat = -0.12

    static func rowSize(compact: Bool, withButtons: Bool) -> CGSize {
        CGSize(width: pillSize(compact: compact).width + wingRoom * 2,
               height: height + headroom + (withButtons ? tabRoom : 0))
    }

    static func panelSize(compact: Bool) -> CGSize {
        let row = rowSize(compact: compact, withButtons: true)
        return CGSize(width: row.width + padding * 2, height: row.height + padding * 2)
    }

    static var pillCenterBelowTop: CGFloat { padding + headroom + height / 2 }

    /// The centred place: the panel's middle under the notch (the screen's middle with none), its
    /// top edge just under the menu bar, which leaves the wings their headroom above the bar.
    static func centred(on geometry: TopGeometry) -> (centerX: CGFloat, top: CGFloat) {
        (geometry.cutoutBand?.midX ?? geometry.frame.midX, geometry.composerTop)
    }

    /// Where the wings rest for a panel whose top edge is at `top` and whose middle is at
    /// `centerX`: one at each end of the bar. The flight lands on exactly this.
    static func restPose(centerX: CGFloat, top: CGFloat, compact: Bool = false) -> WingPose {
        WingPose(
            center: CGPoint(x: centerX, y: top - pillCenterBelowTop),
            wingHeight: wingHeight,
            rootGap: pillSize(compact: compact).width - 2 * tuck,
            lift: lift
        )
    }
}

// MARK: - Views

/// Glass for the controls, paper for the words. Answers use the same paper beside the work.
struct CapsuleView: View {
    @Bindable var model: CapsuleModel

    /// The width of everything under the bar.
    static let width: CGFloat = 336
    private var captions: some View {
        VStack(spacing: WingedLayout.spacing) {
            // Keep decisions first. Transcripts and status never push a button away.
            if let notice = model.notice {
                NoticeView(text: notice, button: model.noticeButton, secondButton: model.noticeSecondButton,
                           action: model.onNoticeButton ?? {}, secondAction: model.onNoticeSecondButton ?? {},
                           close: { [id = model.noticeID] in model.closeNotice(id) },
                           deliberate: model.noticeNeedsClick, terminal: model.terminalNotice,
                           voiceAnswer: model.noticeNeedsClick && model.canSpeakApproval && model.listening,
                           access: model.access, information: model.awaitingInformation ? model : nil,
                           shown: model.visible, window: model.window,
                           rememberCamera: model.displayedReview == nil ? nil : model.rememberCamera)
                    .id(model.noticeID)
            }
            if model.readout == .below {
                ActivityReadout(model: model, inline: false)
            } else if let line = model.statusLine {
                LiveCaption(text: line, icon: model.activity?.symbol)
            }
            if model.transcriptPlacement == .caption {
                LiveCaption(text: model.dictation, transcript: true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        GlassGroup {
            VStack(spacing: WingedLayout.spacing) {
                WingedPill(model: model)
                    .id(model.compact).transition(.identity)
                    .offset(x: model.pillOffset)
                switch model.mode {
                case .attach:
                    AttachView(model: model.attach, permissions: model.onPermissions)
                case .compose:
                    if model.hasCaption {
                        if let space = model.captionSpace {
                            ViewThatFits(in: .vertical) {
                                captions
                                ScrollView(.vertical) { captions }
                                    .scrollBounceBehavior(.basedOnSize)
                                    .frame(width: Self.width, height: space)
                                    .id(model.noticeID)
                            }
                            .frame(maxHeight: space)
                        } else {
                            captions
                        }
                    }
                }
            }
        }
        // Pale lettering on tinted glass, whatever the system's appearance.
        .environment(\.colorScheme, .dark)
        .padding(WingedLayout.padding)
        .frame(width: model.panelWidth)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGSize.self) { $0.size } action: { model.onResize?($0) }
        .scaleEffect(model.visible ? 1 : 0.94, anchor: .top)
        .opacity(model.visible ? 1 : 0)
        .animation(.spring(duration: 0.26, bounce: 0.18), value: model.visible)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onExitCommand { model.onClose?() }
    }
}

/// Apple's glass container, which lets nearby pieces of glass blend; left out when drawing check
/// pictures, where it would hide everything inside it.
private struct GlassGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        if Theme.standIn {
            content
        } else {
            GlassEffectContainer(spacing: 3) { content }
        }
    }
}

/// The bar with a wing at each end. The box and its microphone are one piece of glass; the wings
/// join its two ends, drawn behind it. Grab a wing or an end of the bar to carry it anywhere;
/// under it, when the pointer is over it, are a button that puts Wingsuit away and one for the
/// settings.
/// Real idle composer with a non-interactive text field and no hover controls.
struct ComposerStyleShot: View {
    let style: ComposerStyle
    private let model: CapsuleModel

    init(style: ComposerStyle, art: WingArt?) {
        self.style = style
        model = CapsuleModel()
        model.art = art
        model.compact = style == .mic
        model.wingsShown = style != .notch
        model.wantsFocus = false
    }

    var body: some View {
        GeometryReader { proxy in
            let width: CGFloat = style == .bar ? 470 : (style == .mic ? 202 : 392)
            let scale = min(proxy.size.width / width, proxy.size.height / (style == .mic ? 97 : 124))
            let mid = proxy.size.height / 2
            ZStack {
                LinearGradient(colors: [Color(red: 0.30, green: 0.46, blue: 0.72),
                                        Color(red: 0.61, green: 0.75, blue: 1.0)],
                               startPoint: .top, endPoint: .bottom)
                WingedPill(preview: true, model: model)
                    .fixedSize().scaleEffect(scale)
                    .position(x: proxy.size.width / 2, y: mid + (style == .notch ? 30 : 6) * scale)
                if style == .notch, let art = model.art {
                    let geometry = TopGeometry.sampleNotchedScreen
                    if let band = geometry.cutoutBand,
                       let pose = NotchLayout.restPose(geometry: geometry, island: nil, art: art) {
                        ZStack(alignment: .topLeading) {
                            feather(art.left, pose: pose, left: true)
                            feather(art.right, pose: pose, left: false)
                            Capsule().fill(.black)
                                .frame(width: band.width, height: Tuning.voidHeight)
                                .position(x: 90, y: 22)
                        }
                        .frame(width: 180, height: 44, alignment: .topLeading)
                        .scaleEffect(scale)
                        .position(x: proxy.size.width / 2, y: mid - 32 * scale)
                    }
                }
            }
        }
        .clipped()
    }

    private func feather(_ image: WingImage, pose: WingPose, left: Bool) -> some View {
        let anchor = UnitPoint(x: image.anchor.x, y: 1 - image.anchor.y)
        let width = pose.wingHeight * image.aspect
        let root = 90 + (left ? -1 : 1) * pose.rootGap / 2
        return Image(decorative: image.image, scale: 1)
            .resizable().interpolation(.high)
            .frame(width: width, height: pose.wingHeight)
            .rotationEffect(.radians(left ? pose.lift : -pose.lift), anchor: anchor)
            .offset(x: root - width * anchor.x, y: 22 - pose.wingHeight * anchor.y)
    }
}

private struct WingedPill: View {
    var preview = false
    @Bindable var model: CapsuleModel
    @State private var hovering = Theme.showHover

    /// Carrying the bar. The window moves under the pointer, so positions are read from the
    /// screen, not from the gesture.
    private var carry: some Gesture {
        DragGesture(minimumDistance: 2, coordinateSpace: .global)
            .onChanged { _ in model.onDrag?(false) }
            .onEnded { _ in model.onDrag?(true) }
    }

    var body: some View {
        // Observe the same value as the mic. Reading defaults here left the glass and
        // wing positions at their previous width when only the field redrew.
        let bar = WingedLayout.pillSize(compact: model.compact)
        let tabsBelowPill = model.mode == .compose
        let showsButtons = !preview && hovering && !model.dragging && tabsBelowPill

        // Keep a constant geometry while the pointer crosses the controls. AppKit centers
        // the hosting view during a resize, moving the mic and retriggering hover.
        let row = WingedLayout.rowSize(compact: model.compact, withButtons: tabsBelowPill)
        let midY = WingedLayout.headroom + bar.height / 2
        ZStack(alignment: .topLeading) {
            // The wings sit behind the bar, their roots tucked under its two ends. The flight
            // lands behind it too (its window is a level below, `NSWindow.Level.barFlight`), so
            // nothing changes order as the wings hand over.
            if let art = model.art {
                KeyframeAnimator(initialValue: CGFloat(0), trigger: model.beat) { kick in
                    // The motion is computed from the clock, so it moves only the wings' angle and
                    // can never carry a change of layout along with it. It is the same mood clock
                    // the wings on the notch use, so every style shows a state the same way.
                    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: !model.moodMoving || model.dragging || model.departure != nil)) { _ in
                        let motion = model.wingMotion(at: CACurrentMediaTime(), kick: kick)
                        ZStack(alignment: .topLeading) {
                            wing(art.left, root: CGPoint(x: WingedLayout.wingRoom + WingedLayout.tuck, y: midY), held: held,
                                 moving: motion.lift, tilt: motion.tilt, left: true)
                            wing(art.right, root: CGPoint(x: row.width - WingedLayout.wingRoom - WingedLayout.tuck, y: midY), held: held,
                                 moving: motion.lift, tilt: motion.tilt, left: false)
                        }
                        .frame(width: row.width, height: row.height, alignment: .topLeading)
                    }
                } keyframes: { _ in
                    KeyframeTrack {
                        CubicKeyframe(0.42, duration: 0.11)
                        CubicKeyframe(-0.16, duration: 0.13)
                        CubicKeyframe(0, duration: 0.14)
                    }
                }
                .opacity(model.wingsShown ? 1 : 0)
                // Only the glass fades. Never let its spring leave a second pair behind.
                .animation(nil, value: model.wingsShown)
            }

            Group {
                switch model.mode {
                case .compose:
                    ComposerField(preview: preview, model: model)
                case .attach:
                    if model.compact {
                        Image(systemName: "cpu")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                    } else {
                        Text("Welcome to Wingsuit")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                            .frame(maxWidth: .infinity)
                    }
                }
            }
            .frame(width: bar.width, height: bar.height)
            // The ends of the bar, outside the text, are a handle too.
            .background { Capsule().fill(.clear).contentShape(Capsule()).gesture(carry).pointerStyle(.grabIdle) }
            .wingGlass(in: Capsule(), doubleRule: true)
            .offset(x: WingedLayout.wingRoom, y: WingedLayout.headroom)

            if tabsBelowPill && !preview {
                ComposerTabs(model: model, showsButtons: showsButtons && !model.compact)
                    .frame(width: row.width, height: WingedLayout.tabRoom)
                    .offset(y: WingedLayout.headroom + bar.height + 3)
                if model.compact && showsButtons {
                    ComposerButtons(model: model)
                        .frame(width: 65)
                        .position(x: row.width / 2, y: 3)
                }
            }
        }
        .frame(width: row.width, height: row.height, alignment: .topLeading)
        // Borrow the existing top inset for the hover hit area. The mic and
        // the wings keep the same coordinates as the flight landing.
        .padding(.top, model.compact ? 9 : 0)
        .contentShape(.rect)
        .onHover { inside in
            hovering = inside
        }
        .padding(.top, model.compact ? -9 : 0)
    }

    /// The angle the wings are held at: at rest, or raised a little while carried, like a glide.
    private var held: CGFloat {
        model.dragging && model.departure == nil ? WingedLayout.lift + Tuning.carriedLift : WingedLayout.lift
    }

    /// One wing, hinged at its root, which sits at `root` in the row's coordinates. `held` eases
    /// to each new posture; `moving` (the mood's lift and beats) is applied as it is, and `tilt`
    /// rocks the pair, the left raised by it and the right lowered, as on the notch. Only the
    /// angle is ever animated, never the position. Each wing is a handle for carrying the bar.
    private func wing(_ image: WingImage, root: CGPoint, held: CGFloat, moving: CGFloat, tilt: CGFloat, left: Bool) -> some View {
        let size = CGSize(width: WingedLayout.wingHeight * image.aspect, height: WingedLayout.wingHeight)
        let anchor = UnitPoint(x: image.rootPixel.x / image.pixelSize.width, y: image.rootPixel.y / image.pixelSize.height)
        return Image(decorative: image.image, scale: 1)
            .resizable()
            .interpolation(.high)
            .frame(width: size.width, height: size.height)
            .contentShape(.rect)
            .gesture(carry)
            .pointerStyle(model.dragging ? .grabActive : .grabIdle)
            .animation(.spring(duration: 0.4, bounce: 0.15)) {
                $0.rotationEffect(.radians(left ? held : -held), anchor: anchor)
            }
            .rotationEffect(.radians(left ? moving + tilt : -(moving - tilt)), anchor: anchor)
            .offset(x: root.x - size.width * anchor.x, y: root.y - size.height * anchor.y)
    }
}

/// The symbol and ring carry the same meaning in both composer sizes, even
/// without animation. The center button remains the stop control throughout.
enum ComposerActivity: String {
    case main = "Main", fast = "Fast", thinking = "Thinking", acting = "Acting"
    case waiting = "Waiting", paused = "Paused", starting = "Starting mic"
    case listening = "Listening", hearing = "Hearing you"
    case preparing = "Preparing", speaking = "Speaking"

    enum Ring { case thinking, fast, listening, paused, speaking, acting }

    var ring: Ring? {
        switch self {
        case .main, .thinking, .starting, .preparing: .thinking
        case .fast: .fast
        case .listening: .listening
        case .acting: .acting
        case .paused: .paused
        case .speaking: .speaking
        case .waiting, .hearing: nil
        }
    }

    var symbol: String {
        switch self {
        case .main: "cpu"
        case .fast: "bolt.fill"
        case .thinking: "circle.dotted"
        case .acting: "cursorarrow"
        case .paused: "pause.fill"
        case .waiting: "hourglass"
        case .starting, .listening: "mic.fill"
        case .hearing: "waveform"
        case .preparing: "speaker.fill"
        case .speaking: "speaker.wave.2.fill"
        }
    }

    var showsMic: Bool { self != .listening && self != .hearing && self != .starting }
}

extension CapsuleModel {
    var hearingVoice: Bool { liveMic && (inputWave.active || mood == .hearing || !dictation.isEmpty) }
    private var paused: Bool { status?.hasPrefix("Paused") == true }
    var displayedRole: ActiveModelRole? {
        speaking || paused || decisionVisible || hearingVoice ? nil : activeRole
    }
    var activity: ComposerActivity? {
        if speaking { return playing ? .speaking : .preparing }
        if paused { return .paused }
        if decisionVisible { return .waiting }
        if let displayedRole { return displayedRole == .main ? .main : .fast }
        if hearingVoice { return .hearing }
        if startingMic { return .starting }
        if working { return mood == .acting ? .acting : mood == .waiting ? .waiting : .thinking }
        return liveMic ? .listening : nil
    }
    var activityLabel: String? { activity?.rawValue }
    /// Progress and speech share the empty editor or the same Mic caption.
    /// An approval or an informative status takes priority.
    enum Readout { case hidden, inline, below }
    var readout: Readout {
        guard let activity, activity != .listening, activity != .hearing,
              notice == nil, !awaitingInformation, statusLine == nil, transcriptPlacement == .hidden else {
            return .hidden
        }
        return compact ? .below : .inline
    }

    /// These strings are set by the runner. Requests and transcripts never
    /// supply styling or interpretive commands to this view.
    var activityTitle: String {
        let line = status?.trimmingCharacters(in: CharacterSet(charactersIn: "….")) ?? ""
        switch activity {
        case .main, .fast:
            if line == "Waiting for Main" { return "Waiting" }
            if line.hasPrefix("Checking") { return "Checking" }
            if line.hasPrefix("Updating") { return "Updating" }
            return "Thinking"
        case .acting, .thinking, .paused:
            if !line.isEmpty && (!compact || line.count <= 16) { return line }
            return activityLabel ?? ""
        default: return activityLabel ?? ""
        }
    }
    var activitySince: Date? {
        if displayedRole != nil { return roleSince }
        _ = statusTick
        guard working, !speaking, !decisionVisible, !hearingVoice, !startingMic, status != nil,
              paused || Date().timeIntervalSince(statusSince) >= Tuning.statusAfter else { return nil }
        return statusSince
    }

    static func elapsed(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, min(seconds, 359999)))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    var activityDescription: String {
        let audio = startingMic ? "Starting microphone" : hearingVoice ? "Hearing you" : liveMic ? "Microphone on" : "Microphone off"
        if let role = displayedRole { return "\(role.rawValue) model · \(activityTitle) · \(audio)" }
        let detail = paused ? (status ?? activityTitle) : activityTitle
        return detail.isEmpty || detail == audio ? audio : "\(detail) · \(audio)"
    }
}

@MainActor
enum ActivityInk {
    static let voice = Color(red: 0.80, green: 0.90, blue: 1)
    static let dark = Color(red: 0.07, green: 0.10, blue: 0.24)
    static let transcript = Color(red: 0.10, green: 0.20, blue: 0.58)
    static let frost = Color(red: 0.92, green: 0.94, blue: 1)
}

/// One line for the active phase, model and elapsed time. Only the digits
/// redraw each second. Keep the button and each label at a fixed baseline.
private struct ActivityReadout: View {
    let model: CapsuleModel
    let inline: Bool

    @ViewBuilder private var clock: some View {
        if let start = model.activitySince {
            TimelineView(.periodic(from: start, by: 1)) { context in
                Text(CapsuleModel.elapsed(context.date.timeIntervalSince(start)))
                    .monospacedDigit()
            }
            .id(start)
            .frame(minWidth: inline ? 35 : 28)
            .foregroundStyle(inline ? ActivityInk.voice : ActivityInk.transcript)
        }
    }

    @ViewBuilder private var microphone: some View {
        if model.liveMic && model.activity?.showsMic == true {
            Image(systemName: "mic.fill")
                .font(.system(size: inline ? 12 : 10, weight: .medium))
                .foregroundStyle(inline ? Color.white : Theme.cobalt)
        }
    }

    var body: some View {
        Group {
            if inline {
                HStack(spacing: 8) {
                    if model.text.isEmpty {
                        Text(verbatim: model.activityTitle)
                            .font(WingedLayout.inlineFont)
                            .foregroundStyle(.white)
                        Spacer(minLength: 0)
                    }
                    if let role = model.displayedRole {
                        Text(role.rawValue).foregroundStyle(ActivityInk.voice)
                    }
                    clock
                    microphone
                }
                .font(.system(size: 12, weight: .medium))
            } else {
                HStack(spacing: 8) {
                    Text(verbatim: model.activityTitle)
                        .foregroundStyle(ActivityInk.dark)
                        .font(WingedLayout.captionFont)
                    Spacer(minLength: 0)
                    if let role = model.displayedRole {
                        Text(role.rawValue).foregroundStyle(Theme.cobalt)
                    }
                    clock
                    microphone
                }
                .font(.system(size: 12, weight: .medium))
                .composerCaption()
            }
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(model.activityDescription))
        .help(model.activityDescription)
    }
}

private extension View {
    /// Keep short transcripts and progress at the same baseline. Only a
    /// second line of actual content should make the surface taller.
    @MainActor
    func composerCaption() -> some View {
        padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(width: 256, alignment: .leading)
            .frame(minHeight: 34)
            .activitySurface(in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .frame(width: CapsuleView.width)
    }

    @MainActor
    func activitySurface<S: InsettableShape>(in shape: S) -> some View {
        background(LinearGradient(colors: [.white, ActivityInk.frost], startPoint: .top, endPoint: .bottom), in: shape)
            .overlay(shape.strokeBorder(Color.white.opacity(0.8), lineWidth: 0.75))
            .shadow(color: Theme.cobalt.opacity(0.15), radius: 4, y: 2)
    }
}

/// The controls use fixed endpoints even when a status appears under the mic.
private struct ComposerTabs: View {
    let model: CapsuleModel
    let showsButtons: Bool

    var body: some View {
        ZStack {
            if model.transcriptPlacement == .underMic {
                DictationLine(words: model.dictation)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(ActivityInk.dark)
                    .padding(.horizontal, 10)
                    .frame(width: showsButtons ? 108 : CapsuleView.width - 32, height: 23)
                    .activitySurface(in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .offset(x: showsButtons ? 0 : -model.pillOffset)
            }
            if showsButtons {
                ComposerButtons(model: model).frame(width: 158)
            }
        }
    }
}

private struct ComposerButtons: View {
    let model: CapsuleModel

    var body: some View {
        HStack(spacing: 0) {
            SmallButton(symbol: "chevron.down", help: "Put Wingsuit away") { model.onDismiss?() }
            Spacer(minLength: 0)
            SmallButton(symbol: "gearshape", help: "Settings") { model.onSettings?() }
        }
    }
}

private struct SmallButton: View {
    let symbol: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .bold))
                .foregroundStyle(Theme.ink)
                .frame(width: 21, height: 21)
                .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .wingGlass(in: Circle())
        .help(help)
    }
}

/// One line of read-only speech over an empty editor. Keep the newest words
/// visible even when the field doesn't have keyboard focus.
private struct DictationLine: View {
    let words: String
    var body: some View {
        Text(verbatim: words)
            .lineLimit(1)
            .truncationMode(.head)
            .frame(maxWidth: .infinity, alignment: .leading)
            .allowsHitTesting(false)
    }
}

/// Compact mode normally hides the editor. Never leave a question with only a Skip button.
private struct CompactReply: View {
    @Bindable var model: CapsuleModel
    @FocusState private var focused: Bool

    var body: some View {
        let ink = NoteLook.colors(for: nil).ink
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                if model.transcriptPlacement == .field {
                    DictationLine(words: model.dictation)
                } else if model.text.isEmpty {
                    Text("Your answer").foregroundStyle(ink.opacity(0.75)).allowsHitTesting(false)
                }
                if Theme.standIn {
                    Text(verbatim: model.text).lineLimit(1)
                } else {
                    TextField("", text: model.editingText)
                        .textFieldStyle(.plain)
                        .accessibilityLabel("Your answer")
                        .focused($focused)
                        .onSubmit { model.sendText() }
                        .task(id: model.visible && model.wantsFocus) { focused = model.visible && model.wantsFocus }
                }
            }
            Spacer(minLength: 0)
            Button { model.sendText() } label: {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 24))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Submit answer")
            .disabled(model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .font(.system(size: NoteLook.textSize))
        .foregroundStyle(ink)
        .padding(.leading, 16)
        .padding(.trailing, 8)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

extension CapsuleModel {
    /// Changes the mood at `time` (now, unless a check picture needs a given moment).
    /// `restart` begins the same mood again: a new action gets a new beat.
    func setMood(_ next: WingMood, restart: Bool = false, at time: Double = CACurrentMediaTime()) {
        guard next != mood || restart else { return }
        mood = next
        moodClock.set(next, at: time, restart: restart)
        keepMoving()
    }

    /// The wings have just landed on the composer, at rest: the mood blends in from rest from
    /// `time`, so the composer's wings take over exactly where the flying pair stopped, whatever
    /// the mood (a problem's droop, listening).
    func moodFromRest(at time: Double = CACurrentMediaTime()) {
        moodClock.startFromRest(at: time)
        keepMoving()
    }

    /// Asks for fresh frames while the mood moves; a mood that settles by itself stops asking
    /// once it has.
    private func keepMoving() {
        moodMoving = true
        moodSettle?.cancel()
        let next = mood, after = mood.settlesAfter + 0.08
        moodSettle = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(after))
            guard !Task.isCancelled, let self, self.mood == next else { return }
            self.moodMoving = false
        }
    }

    /// The line under the bar for slow or blocked moments, or nil (`WingMood.statusLine`).
    var statusLine: String? {
        _ = statusTick
        guard notice == nil, transcriptPlacement == .hidden, !awaitingInformation else { return nil }
        guard let line = WingMood.statusLine(mood: mood, status: status, voiceStatus: voiceStatus,
                                           statusAge: Date().timeIntervalSince(statusSince), questionShown: false)
        else { return nil }
        // The elapsed clock already accompanies the current activity. A long
        // wait should not open another window-sized caption saying "Thinking".
        if line == status, activity != nil, !line.hasPrefix("Recording "),
           paused || line.count <= (compact ? 16 : 26) { return nil }
        return line.trimmingCharacters(in: CharacterSet(charactersIn: "…."))
    }

    /// A new status starts its own clock; once it has run `Tuning.statusAfter` seconds unchanged,
    /// the line is drawn again so it can show.
    fileprivate func statusChanged() {
        statusSince = Date()
        statusTimer?.cancel()
        guard let current = status else { return }
        statusTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Tuning.statusAfter + 0.05))
            guard !Task.isCancelled, let self, self.status == current else { return }
            self.statusTick += 1
        }
    }

    func sendText() {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        text = ""
        if !words.isEmpty { onSubmit?(words) }
    }
}

/// The inside of the bar: type here, or press the microphone and talk. One box, two ways in. In
/// the compact size, only the microphone.
private struct ComposerField: View {
    var preview = false
    @Bindable var model: CapsuleModel
    @FocusState private var focused: Bool

    /// What typing does now: start a request ("Ask Wingsuit"), add to the task that is running,
    /// answer a question, or nothing while the microphone listens.
    private var placeholder: String {
        if model.awaitingInformation { return "Your answer" }
        if model.speaking { return model.playing ? "Speaking" : "Preparing voice" }
        if model.working { return "Add to this task" }
        if model.startingMic { return "Starting microphone" }
        return "Ask Wingsuit"
    }

    var body: some View {
        if model.compact {
            RoundButton(model: model)
        } else {
            HStack(spacing: 8) {
                ZStack(alignment: .leading) {
                    // Drawn here rather than as the field's own prompt, which ignores our colour.
                    if model.transcriptPlacement == .field {
                        DictationLine(words: model.dictation).foregroundStyle(ActivityInk.voice)
                    } else if model.text.isEmpty {
                        if model.readout == .inline {
                            ActivityReadout(model: model, inline: true)
                                .allowsHitTesting(false)
                        } else {
                            Text(placeholder)
                                .foregroundStyle(Theme.ink.opacity(0.82))
                                .allowsHitTesting(false)
                        }
                    }
                    if Theme.standIn || preview {
                        Text(verbatim: model.text).foregroundStyle(.white).lineLimit(1)
                    } else {
                        TextField("", text: model.editingText)
                            .textFieldStyle(.plain)
                            .foregroundStyle(.white)
                            .accessibilityLabel(Text(placeholder))
                            .tint(Theme.ink)
                            .focused($focused)
                            .onSubmit { model.sendText() }
                    }
                }
                .font(WingedLayout.inlineFont)
                .frame(maxWidth: .infinity, alignment: .leading)
                if !model.text.isEmpty && model.readout == .inline {
                    ActivityReadout(model: model, inline: true).fixedSize()
                }
                RoundButton(model: model)
            }
            .padding(.leading, 20)
            .padding(.trailing, (WingedLayout.height - WingedLayout.buttonSize) / 2)
            .task(id: model.visible && model.wantsFocus) {
                guard model.visible, model.wantsFocus else { focused = false; return }
                try? await Task.sleep(for: .milliseconds(90))
                guard !Task.isCancelled else { return }
                focused = true
            }
        }
    }
}

/// The round button set into the end of the bar: the microphone, or Stop while Wingsuit is
/// working. It fills in when it is the thing in use, and its face shows the state, the same in
/// every style (`ButtonFace`).
private struct RoundButton: View {
    @Bindable var model: CapsuleModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let face = ButtonFace(mood: model.mood, working: model.working, speaking: model.speaking,
                              listening: model.liveMic, preparing: model.startingMic,
                              playing: model.playing, inputActive: model.hearingVoice)
        let label = model.speaking ? "Stop speaking" : model.working ? "Stop task" :
            model.startingMic ? "Cancel microphone" : model.listening ? "Stop listening" : "Start listening"
        Button {
            if face.stops {
                model.onStop?()
            } else {
                model.listening.toggle()
                model.onMicrophone?(model.listening)
            }
        } label: {
            ZStack {
                Circle().fill(LinearGradient(colors: [.white, ActivityInk.frost],
                                             startPoint: .top, endPoint: .bottom))
                    .opacity(face.lit ? 1 : 0.14)
                    .frame(width: WingedLayout.buttonSize, height: WingedLayout.buttonSize)
                VoiceGlyph(face: face, wave: model.inputWave, reduceMotion: reduceMotion)
                    .foregroundStyle(face.lit ? Theme.cobalt : Theme.ink)
                    .accessibilityHidden(true)
                if let ring = model.activity?.ring {
                    StateRing(reduceMotion: reduceMotion, ring: ring).frame(width: 0, height: 0)
                }
                if face.badge {
                    Image(systemName: "exclamationmark")
                        .font(.system(size: 8, weight: .black))
                        .foregroundStyle(ActivityInk.dark)
                        .frame(width: 12, height: 12)
                        .background(.white, in: .circle)
                        .overlay(Circle().strokeBorder(Theme.cobalt, lineWidth: 1))
                        .offset(x: 11, y: -11)
                }
            }
            .frame(width: WingedLayout.buttonSize, height: WingedLayout.buttonSize)
            .contentShape(.circle)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeInOut(duration: Tuning.indicatorBlend), value: face)
        .accessibilityLabel(Text(label))
        .accessibilityValue(Text(model.activityLabel != nil ? model.activityDescription : face.status))
        .help((model.activityLabel != nil ? model.activityDescription : face.status) + " · " + label)
    }
}

/// A short history of gated microphone levels. No audio samples leave the recognizer.
struct InputWave: Equatable {
    private(set) var levels = [CGFloat](repeating: 0, count: 5)
    var active: Bool { levels.contains { $0 > 0 } }

    mutating func append(_ level: Float) {
        levels.removeFirst()
        levels.append(level.isFinite ? CGFloat(min(1, max(0, level))) : 0)
    }

    func heights(reduceMotion: Bool) -> [CGFloat] {
        let rest: [CGFloat] = [4, 9, 14, 8, 5]
        guard !reduceMotion, active else { return rest }
        return zip(rest, levels).map { baseline, level in
            baseline * 0.65 + level * (18 - baseline * 0.65)
        }
    }
}

/// Stop stays visible throughout a task and during synthesis. Input uses five
/// level bars. Sound from the Mac uses outward arcs on either side of Stop.
struct ButtonFace: Equatable {
    enum Ring: Equatable { case none, arc }
    enum Signal: Equatable { case none, input, output }

    var symbol: String
    var lit: Bool
    var ring: Ring = .none
    var signal: Signal = .none
    var badge = false
    var stops: Bool
    var status: String

    var symbolSize: CGFloat { stops ? (signal == .none ? 12 : 9) : (symbol == "checkmark" ? 14 : 15) }

    init(mood: WingMood, working: Bool, speaking: Bool, listening: Bool, preparing: Bool = false,
         playing: Bool = false, inputActive: Bool = false) {
        stops = working || speaking
        let hearing = listening && !preparing && (inputActive || mood == .hearing)
        status = mood.title
        if speaking {
            symbol = "stop.fill"
            lit = playing
            if playing {
                signal = .output
                status = listening ? "Speaking · You can interrupt" : "Speaking"
            } else {
                ring = .arc
                status = "Preparing voice"
            }
            return
        }
        if hearing {
            signal = .input
            status = "Hearing you"
            symbol = working ? "stop.fill" : "waveform"
            lit = true
            return
        }
        if working {
            symbol = "stop.fill"
            lit = mood != .thinking && mood != .waiting
            if mood == .thinking { ring = .arc }
            return
        }
        if preparing {
            status = "Starting microphone"
            symbol = "mic"; lit = false; ring = .arc
            return
        }
        switch mood {
        case .hearing, .listening: symbol = "mic"; lit = listening
        case .done: symbol = "checkmark"; lit = true
        case .problem: symbol = "mic"; lit = listening; badge = true
        default: symbol = "mic"; lit = listening
        }
    }
}

private struct VoiceGlyph: View {
    let face: ButtonFace
    let wave: InputWave
    let reduceMotion: Bool

    var body: some View {
        ZStack {
            if face.signal != .input || face.stops {
                Image(systemName: face.symbol)
                    .font(.system(size: face.symbolSize, weight: .semibold))
                    .offset(y: face.signal == .input ? -4 : 0)
                    .contentTransition(.opacity)
            }
            if face.signal == .input {
                let heights = wave.heights(reduceMotion: reduceMotion)
                HStack(spacing: 1.75) {
                    ForEach(heights.indices, id: \.self) { i in
                        Capsule().frame(width: 2.25, height: heights[i] * (face.stops ? 0.47 : 1))
                    }
                }
                .offset(y: face.stops ? 6 : 0)
                .animation(reduceMotion ? nil : .easeOut(duration: Tuning.meterBlend), value: heights)
            }
            if face.signal == .output {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
                    let time = context.date.timeIntervalSinceReferenceDate
                    let phase = time.truncatingRemainder(dividingBy: Tuning.playbackPulse) / Tuning.playbackPulse
                    ZStack {
                        ForEach(0..<2, id: \.self) { band in
                            let size: CGFloat = band == 0 ? 15 : 22
                            let light = cos(2 * Double.pi * (phase - 0.20 * Double(band)))
                            ForEach([0, 180], id: \.self) { angle in
                                Circle().trim(from: 0, to: 0.20)
                                    .stroke(style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
                                    .frame(width: size, height: size)
                                    .rotationEffect(.degrees(Double(angle) - 36))
                                    .opacity(reduceMotion ? 1 : 0.72 + 0.28 * light)
                            }
                        }
                    }
                }
                .frame(width: 24, height: 24)
            }
        }
        .frame(width: WingedLayout.buttonSize, height: WingedLayout.buttonSize)
    }
}

private struct StateRing: View {
    let reduceMotion: Bool
    let ring: ComposerActivity.Ring

    var body: some View {
        let still = reduceMotion || (ring != .fast && ring != .thinking)
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { context in
            let seconds = context.date.timeIntervalSinceReferenceDate
            let period = Tuning.loadingTurn * (ring == .fast ? 0.8 : 1.3)
            let turn = still ? 0 : seconds.truncatingRemainder(dividingBy: period) / period
            ZStack {
                Circle().stroke(ActivityInk.voice.opacity(0.20), lineWidth: 1)
                switch ring {
                case .listening, .speaking:
                    Circle().stroke(.white.opacity(0.55), lineWidth: 1)
                case .paused, .acting:
                    // Stationary side rails for pause. Four small corners mark
                    // a physical action, with no extra spinner or caption.
                    ForEach(0..<(ring == .acting ? 4 : 2), id: \.self) { index in
                        Circle().trim(from: 0, to: ring == .acting ? 0.12 : 0.34)
                            .stroke(.white, style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(ring == .acting ? Double(index) * 90 + 23 : Double(index) * 180 - 61))
                    }
                case .fast, .thinking:
                    ForEach(0..<(ring == .thinking ? 1 : 2), id: \.self) { index in
                        let sweep = ring == .fast ? 0.30 : 0.60
                        Circle().trim(from: 0, to: CGFloat(sweep))
                            .stroke(AngularGradient(colors: [.white.opacity(0), .white],
                                                    center: .center, startAngle: .zero,
                                                    endAngle: .degrees(sweep * 360)),
                                    style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                            .rotationEffect(.degrees(turn * 360 - 90 + Double(index) * 180))
                    }
                }
            }
            .frame(width: WingedLayout.buttonSize + 6, height: WingedLayout.buttonSize + 6)
        }
        .frame(width: WingedLayout.buttonSize + 8, height: WingedLayout.buttonSize + 8)
        .allowsHitTesting(false)
    }
}

/// These captions track an active recording, transcription or task. Stopping stays on the mic.
private struct LiveCaption: View {
    let text: String
    var icon: String?
    var transcript = false

    var body: some View {
        let message = Text(verbatim: text)
            .font(WingedLayout.captionFont)
            .lineSpacing(2)
            .foregroundStyle(ActivityInk.dark)
            .fixedSize(horizontal: false, vertical: true)
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            if transcript {
                Text("You")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.cobalt)
                    .fixedSize()
            } else if let icon {
                Image(systemName: icon)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Theme.cobalt)
                    .accessibilityHidden(true)
            }
            ViewThatFits(in: .vertical) {
                message
                ScrollView(.vertical) { message.frame(maxWidth: .infinity, alignment: .leading) }
                    .defaultScrollAnchor(transcript ? .bottom : .top)
                    .frame(height: 144)
            }
            .frame(maxHeight: 144)
        }
        .composerCaption()
        .transition(.opacity)
    }
}

/// A single paper surface for ordinary notices, questions, reviews and permissions.
/// Keep text literal, especially untrusted questions and exact terminal commands.
private struct NoticeView: View {
    let text: String
    let button: String?
    let secondButton: String?
    let action: () -> Void
    let secondAction: () -> Void
    let close: () -> Void
    let deliberate: Bool
    let terminal: Bool
    let voiceAnswer: Bool
    let access: CapsuleModel.Access?
    let information: CapsuleModel?
    let shown: Bool
    let window: NSWindow?
    let rememberCamera: (() -> Void)?

    @State private var hovered = false
    @State private var appearedAt = Date.distantFuture
    private let look = NoteLook.colors(for: nil)

    private var headingTitle: String? { access?.title ?? information?.questionSource }
    private var interactive: Bool { deliberate || headingTitle != nil || button != nil || secondButton != nil }

    var body: some View {
        HStack(alignment: .top, spacing: 5) {
            if secondButton == nil { closeButton.padding(.top, 3) }
            VStack(alignment: .leading, spacing: 10) {
                if let headingTitle { heading(headingTitle) }
                ViewThatFits(in: .vertical) {
                    message
                    ScrollView(.vertical) { message }.frame(height: 144)
                }
                .frame(maxHeight: 144, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
                if let information, information.compact { CompactReply(model: information) }
                if information == nil, button != nil || secondButton != nil {
                    HStack(alignment: .center, spacing: 8) {
                        if let secondButton { secondary(secondButton) }
                        if let button {
                            Button(button, action: guarded(action))
                                .buttonStyle(DecisionStyle(primary: true))
                                .accessibilityHint(voiceAnswer ? "You can also say yes." : "")
                                .focusable(!deliberate && access == nil)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                    if let rememberCamera {
                        Button("Allow for This Model", action: guarded(rememberCamera))
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.cobalt)
                            .focusable(false)
                            .frame(maxWidth: .infinity)
                            .accessibilityHint("Allow future camera requests until revoked in Permissions or Main changes.")
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .foregroundStyle(look.ink)
            .tint(Theme.cobalt)
            .padding(.horizontal, 15)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(NotePaper().fill(look.paper).shadow(color: .black.opacity(0.13), radius: 7, y: 3))
            .overlay(NotePaper().stroke(Theme.cobalt.opacity(0.13), lineWidth: 0.7).allowsHitTesting(false))
        }
        .frame(width: CapsuleView.width, alignment: .leading)
        .environment(\.colorScheme, .light)
        .onAppear { appearedAt = shown ? Date() : .distantFuture }
        .onChange(of: "\(text)|\(button ?? "")|\(secondButton ?? "")|\(shown)") {
            appearedAt = shown ? Date() : .distantFuture
        }
    }

    /// For an approval, lets an action through only for a real left click in this panel, made
    /// at least 400 ms after the question appeared and not posted by Wingsuit. Anything else that
    /// presses the button (a key, Accessibility's press from VoiceOver or another agent, which
    /// comes with no event or an old one) is ignored: the owner's yes is their own click.
    private func guarded(_ action: @escaping () -> Void) -> () -> Void {
        guard deliberate else { return action }
        return {
            guard let event = NSApp.currentEvent, [.leftMouseDown, .leftMouseUp].contains(event.type),
                  OwnerWords.sentByOwnersHand(event, bar: window, askedAt: appearedAt) else { return }
            action()
        }
    }

    private var closeButton: some View {
        let label = "Close message"
        return Button(action: guarded(close)) {
            NoteMarkIcon(color: NoteLook.markColor(paper: nil), hovered: hovered)
                .frame(width: NoteMark.size, height: NoteMark.size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(!deliberate)
        .onHover { hovered = $0 }
        .accessibilityLabel(Text(label))
        .help(label)
    }

    private func heading(_ title: String) -> some View {
        HStack(spacing: 7) {
            Image(systemName: access?.symbol ?? "bubble.left")
                .font(.system(size: 12, weight: .semibold))
                .frame(width: 23, height: 23)
                .background(Theme.cobalt.opacity(0.075), in: Circle())
                .accessibilityHidden(true)
            Text(verbatim: title).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 1)
            if information != nil, let secondButton {
                secondary(secondButton).frame(width: 64)
            }
        }
        .foregroundStyle(Theme.cobalt)
        .font(.system(size: 13, weight: .semibold))
    }

    private func secondary(_ title: String) -> some View {
        Button(title, action: guarded(secondAction))
            .buttonStyle(DecisionStyle(primary: false))
            .accessibilityHint(voiceAnswer ? "You can also say no." : "")
            .focusable(!deliberate && access == nil && information == nil)
    }

    private var message: some View {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        return VStack(alignment: .leading, spacing: 8) {
            Group {
                if interactive {
                    Text(verbatim: terminal && lines.count == 2 ? String(lines[0]) : text)
                } else {
                    WrittenText(content: AttributedString(text), accent: Theme.cobalt).id(text)
                }
            }
                .font(.system(size: 15, weight: deliberate ? .medium : .regular))
                .lineSpacing(3)
                .multilineTextAlignment(.leading)
            if terminal, lines.count == 2 {
                Text(verbatim: String(lines[1]))
                    .font(.system(size: 13, design: .monospaced))
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(look.ink.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    private struct DecisionStyle: ButtonStyle {
        let primary: Bool
        func makeBody(configuration: Configuration) -> some View {
            let ink = Theme.cobalt
            return configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(primary ? .white : ink)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 31)
                .background(primary ? ink : ink.opacity(0.065), in: Capsule())
                .contentShape(Rectangle())
                .opacity(configuration.isPressed ? 0.76 : 1)
        }
    }
}

// MARK: - The panel

/// Owns the panel. It can take the keyboard without bringing Wingsuit forward, resizes itself to
/// whatever it is showing, hangs from its top edge, and stays where the owner drags it.
@MainActor
final class CapsuleController: NSObject {
    let model = CapsuleModel()
    private let panel: OverlayPanel
    private var hideTask: Task<Void, Never>?
    /// The top edge and the middle of the panel, in AppKit's global coordinates.
    private var top: CGFloat = 0
    private var centerX: CGFloat = 0
    private var bounds = CGRect.zero
    /// A request to recenter uses the same camera axis and safe top as opening the panel.
    private var topCenter: (centerX: CGFloat, top: CGFloat) = (0, 0)
    private var size: CGSize
    /// The grab relative to the pill. A growing transcript cannot change the grip.
    private var grip: CGPoint?
    /// The place the owner chose (the one they left it in, the centred place, or where they last
    /// carried it), before `clamp` keeps it whole on this screen at this size. This is what is
    /// saved, so a place moved in only to fit (the wider bar after the mic, a smaller screen)
    /// never replaces the one the owner left.
    private var chosen: (centerX: CGFloat, top: CGFloat)?

    private static let savedX = "composerCenterX"
    private static let savedTop = "composerTop"
    /// With the wings on the notch the composer has a place of its own, kept apart from the
    /// winged bar's, so moving one never moves the other.
    private static let savedNotchX = "notchComposerCenterX"
    private static let savedNotchTop = "notchComposerTop"
    /// Which of the two places is in use.
    private var underNotch = false
    private var keys: (x: String, top: String) { Self.keys(underNotch: underNotch) }
    private static func keys(underNotch: Bool) -> (x: String, top: String) {
        underNotch ? (savedNotchX, savedNotchTop) : (savedX, savedTop)
    }
    /// "When it opens": centred every time, instead of where the owner left it.
    static let centredSetting = "centerComposerOnOpen"

    override init() {
        size = WingedLayout.panelSize(compact: model.compact)
        panel = OverlayPanel(frame: CGRect(origin: .zero, size: size), clickThrough: false, allowsKey: true)
        panel.level = .composer
        super.init()
        let content = FirstClickHostingView(rootView: CapsuleView(model: model))
        content.sizingOptions = []
        panel.contentView = content
        model.window = panel
        model.reserveWidth = { [weak self] width in
            guard let self, self.model.departure == nil, width > self.size.width else { return }
            self.size.width = width
            self.refit()
        }
        model.onDrag = { [weak self] ended in self?.carry(at: NSEvent.mouseLocation, ended: ended) }
        model.onResize = { [weak self] size in
            guard let self, size.width > 1, size.height > 1 else { return }
            self.size = CGSize(width: max(self.model.panelWidth, ceil(size.width)), height: ceil(size.height))
            guard self.model.departure == nil else { return }
            self.refit()
        }
    }

    /// Update the hidden panel too, before ordering it in front for a new flight.
    func setCompact(_ compact: Bool) {
        guard model.compact != compact else { return }
        model.compact = compact
        if !model.visible {
            size = WingedLayout.panelSize(compact: compact)
            size.width = model.panelWidth
            refit()
        }
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    var isShown: Bool { model.visible }

    /// Where the composer is on screen, so actions never click it.
    var frame: CGRect { panel.isVisible ? panel.frame : .zero }

    /// Decides where the composer goes on this screen, before it is shown, so it never moves
    /// once it is: where the owner left it, or, with "When it opens" set to centre (or nothing
    /// left yet), the centred place, which is the same in every style (`WingedLayout.centred`).
    /// On the notch the composer has a place of its own to come back to, kept apart from the
    /// winged bar's, so moving one never moves the other. Call before `restPose` and `show`.
    func settle(on geometry: TopGeometry, underNotch: Bool = false, defaults: UserDefaults = .standard) {
        model.departure = nil
        model.displayedMotion = nil
        panel.ignoresMouseEvents = false
        self.underNotch = underNotch
        bounds = geometry.workArea
        topCenter = WingedLayout.centred(on: geometry)
        let place = Self.place(on: geometry, underNotch: underNotch, defaults: defaults)
        chosen = place
        (centerX, top) = place
        size.width = model.panelWidth
        refit()
    }

    func updateVisibleArea(_ geometry: TopGeometry) {
        let atCamera = chosen.map { $0 == topCenter } ?? false
        bounds = geometry.workArea
        topCenter = WingedLayout.centred(on: geometry)
        if atCamera { chosen = topCenter }
        refit()
    }

    /// Where `settle` puts the composer: the place it was left in this look, or centred.
    static func place(on geometry: TopGeometry, underNotch: Bool, defaults: UserDefaults = .standard) -> (centerX: CGFloat, top: CGFloat) {
        let keys = keys(underNotch: underNotch)
        guard !defaults.bool(forKey: centredSetting), defaults.object(forKey: keys.x) != nil,
              defaults.object(forKey: keys.top) != nil else { return WingedLayout.centred(on: geometry) }
        // Older versions saved the physical screen edge for a top placement.
        return (defaults.double(forKey: keys.x), min(defaults.double(forKey: keys.top), geometry.composerTop))
    }

    /// Where the wings rest: one at each end of the pill.
    func restPose() -> WingPose {
        WingedLayout.restPose(centerX: centerX, top: top, compact: model.compact)
    }

    /// Where the composer's own wings are at `time`: at rest on the bar, raised or lowered and
    /// rocked as the mood holds them. The flight home leaves from exactly here.
    func currentPose(at time: Double = CACurrentMediaTime()) -> WingPose {
        if let departure = model.departure { return departure.pose }
        var pose = restPose()
        let motion = model.moodClock.motion(at: time)
        pose.lift += motion.lift
        pose.tilt = motion.tilt
        return pose
    }

    /// A live transcript can disappear as the mic stops. Hold the actual window and
    /// last rendered angle until the overlay takes over, without changing saved placement.
    func freezeForDeparture() {
        guard model.departure == nil else { return }
        var pose = currentPose()
        if let motion = model.displayedMotion {
            pose.lift = WingedLayout.lift + motion.lift
            pose.tilt = motion.tilt
        }
        if model.dragging { pose.lift += Tuning.carriedLift }
        model.departure = (pose, model.panelWidth)
        grip = nil
        model.dragging = false
        panel.ignoresMouseEvents = true
    }

    /// Opens the panel where `settle` put it. It takes the keyboard only when `focus` is set, so
    /// it never pulls typing away from another app uninvited.
    func show(focus: Bool) {
        hideTask?.cancel()
        panel.contentView?.layoutSubtreeIfNeeded()
        size.width = model.panelWidth
        refit()
        if focus {
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.orderFrontRegardless()
        }
        model.wantsFocus = focus
        model.visible = true
    }

    /// Gives the keyboard back to the app the owner was using, leaving the bar on screen. Called
    /// when Wingsuit starts working on the Mac and before it presses keys: while the bar has the
    /// keyboard, keys posted for the app in front land in the composer instead. True when the bar,
    /// or Wingsuit, had the keyboard.
    @discardableResult
    func releaseKeyboard() -> Bool {
        model.wantsFocus = false
        let active = NSApp.isActive
        guard panel.isKeyWindow || active else { return false }
        panel.makeFirstResponder(nil)
        // Wingsuit in front (the Dock started it): the app before it gets the front back.
        if active { NSApp.deactivate() }
        // A panel that leaves the screen stops being key; it comes straight back without the
        // keyboard, since ordering it in front does not make it key.
        if panel.isKeyWindow, panel.isVisible {
            panel.orderOut(nil)
            panel.orderFrontRegardless()
        }
        return true
    }

    func hide() {
        guard model.visible || panel.isVisible else { return }
        // Where it was left, centred or carried, is where "When it opens" brings it back.
        remember()
        model.visible = false
        model.listening = false
        hideTask?.cancel()
        hideTask = Task { [panel] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
        }
    }

    /// Always fit the controls first. Only the paper beneath them grows and scrolls.
    /// Leave room below even a low placement for one normal two-line decision.
    private var minimumTop: CGFloat {
        let idle = WingedLayout.panelSize(compact: model.compact)
        return min(topCenter.top, bounds.maxY, bounds.minY + idle.height + WingedLayout.spacing + 164)
    }

    private func refit() {
        guard model.departure == nil else { return }
        if grip == nil, let chosen { (centerX, top) = chosen }
        clamp()
        place()
    }

    private func clamp() {
        guard bounds.width > 0 else { return }
        let minimum = WingedLayout.panelSize(compact: model.compact)
        let half = min(bounds.width, minimum.width) / 2
        centerX = min(max(centerX, bounds.minX + half), bounds.maxX - half)
        let floor = model.mode == .attach ? max(minimumTop, bounds.minY + size.height) : minimumTop
        top = min(max(top, floor), topCenter.top, bounds.maxY)
    }

    private func place() {
        guard bounds.width > 0 else { return }
        let width = min(size.width, bounds.width)
        let height = min(size.height, max(1, top - bounds.minY))
        let panelX = min(max(centerX, bounds.minX + width / 2), bounds.maxX - width / 2)
        let offset = centerX - panelX
        let space = max(1, top - bounds.minY - WingedLayout.panelSize(compact: model.compact).height - WingedLayout.spacing)
        if model.pillOffset != offset { model.pillOffset = offset }
        if model.captionSpace != space { model.captionSpace = space }
        let frame = CGRect(x: panelX - width / 2, y: top - height, width: width, height: height)
        if frame != panel.frame { panel.setFrame(frame, display: true) }
    }

    /// Moves the panel with the pointer while the owner carries it.
    func carry(at pointer: CGPoint, ended: Bool, defaults: UserDefaults = .standard) {
        guard model.departure == nil else { return }
        if ended {
            clamp()
            chosen = (centerX, top)
            grip = nil
            model.dragging = false
            place()
            remember(in: defaults)
            return
        }
        if grip == nil {
            grip = CGPoint(x: pointer.x - centerX, y: pointer.y - top)
            model.dragging = true
        }
        guard let grip else { return }
        // Clamp while the pointer moves too, before AppKit can put the mic behind the island.
        centerX = pointer.x - grip.x
        top = pointer.y - grip.y
        clamp()
        place()
    }

    /// The named places the composer can be moved to by asking ("move it to the right").
    nonisolated static let spots = ["top center", "top left", "top right", "middle", "bottom left", "bottom center", "bottom right"]

    /// Moves the composer to a named place on its screen and keeps it there, as if the owner had
    /// carried it there. False when it is not on a screen yet.
    @discardableResult
    func move(to spot: String, defaults: UserDefaults = .standard) -> Bool {
        guard bounds.width > 0, grip == nil else { return false }
        let idle = WingedLayout.panelSize(compact: model.compact)
        let half = idle.width / 2, margin: CGFloat = 12
        let x: CGFloat = spot.hasSuffix("left") ? bounds.minX + half + margin
            : spot.hasSuffix("right") ? bounds.maxX - half - margin
            : spot == "top center" ? topCenter.centerX : bounds.midX
        let y: CGFloat = spot.hasPrefix("top") ? topCenter.top
            : spot.hasPrefix("bottom") ? min(topCenter.top, minimumTop + margin) : bounds.midY + idle.height / 2
        moveAnchor(centerX: x, top: y, defaults: defaults)
        return true
    }

    /// Nudge the pill, independent of the caption width or height.
    @discardableResult
    func move(_ move: ComposerMove, on screen: NSScreen, defaults: UserDefaults = .standard) -> Bool {
        guard grip == nil, let anchor = chosen else { return false }
        let idle = WingedLayout.panelSize(compact: model.compact)
        let left = bounds.minX + idle.width / 2, right = bounds.maxX - idle.width / 2
        let bottom = minimumTop, ceiling = min(topCenter.top, bounds.maxY)
        guard left <= right, bottom <= ceiling else { return false }
        let x = min(max(anchor.centerX, left), right)
        let y = min(max(anchor.top, bottom), ceiling)
        var destination = anchor
        switch move {
        case .belowDate:
            // The clock occupies the right end of the menu bar. The panel already
            // includes padding around both wings, so its right edge can sit flush.
            guard x != right || y != ceiling else { return false }
            destination = (right, ceiling)
        case .nudge(let direction, let amount):
            guard let step = amount.distance(direction, on: screen) else { return false }
            switch direction {
            case .up: destination.top = min(y + step, ceiling)
            case .down: destination.top = max(y - step, bottom)
            case .left: destination.centerX = max(x - step, left)
            case .right: destination.centerX = min(x + step, right)
            }
            if direction == .left || direction == .right {
                guard destination.centerX != x else { return false }
            } else {
                guard destination.top != y else { return false }
            }
        }
        moveAnchor(centerX: destination.centerX, top: destination.top, defaults: defaults)
        return true
    }

    private func moveAnchor(centerX: CGFloat, top: CGFloat, defaults: UserDefaults) {
        chosen = (centerX, top)
        // A pending frame animation could restore an obsolete size after a notice resizes the panel.
        refit()
        remember(in: defaults)
    }

    /// The named place nearest to where the composer is now.
    var spot: String {
        guard bounds.width > 0 else { return "top center" }
        let col = centerX < bounds.minX + bounds.width / 3 ? "left" : centerX > bounds.maxX - bounds.width / 3 ? "right" : "center"
        let mid = top - WingedLayout.panelSize(compact: model.compact).height / 2
        let row = mid > bounds.maxY - bounds.height / 3 ? "top" : mid < bounds.minY + bounds.height / 3 ? "bottom" : "middle"
        if row == "middle" { return "middle" }
        return "\(row) \(col)"
    }

    /// Saves the place the owner chose, so the composer comes back exactly there next time.
    func remember(in defaults: UserDefaults = .standard) {
        guard bounds.width > 0, let chosen else { return }
        Self.save(chosen, underNotch: underNotch, atCamera: chosen == topCenter, in: defaults)
    }

    /// "When it opens" was changed: the setting is stored and applies the next time the
    /// composer opens. The composer stays exactly where it is now ("It could just be where I
    /// left it").
    func centredChanged(_ centred: Bool, defaults: UserDefaults = .standard) {
        defaults.set(centred, forKey: Self.centredSetting)
    }

    static func save(_ place: (centerX: CGFloat, top: CGFloat), underNotch: Bool, atCamera: Bool = false,
                     in defaults: UserDefaults = .standard) {
        let keys = keys(underNotch: underNotch)
        // No saved X means the camera on the current display. Storing its old
        // coordinate would put the mic off centre after a resolution change.
        if atCamera { defaults.removeObject(forKey: keys.x) }
        else { defaults.set(Double(place.centerX), forKey: keys.x) }
        defaults.set(Double(place.top), forKey: keys.top)
    }

}

/// A click on the bar acts at once, even when the bar is not the key window, instead of only
/// bringing it forward.
private final class FirstClickHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
