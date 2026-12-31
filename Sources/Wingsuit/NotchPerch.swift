import AppKit
import QuartzCore
// ScreenCaptureKit's filter is an Objective-C object Swift does not yet know to be safe to share;
// it is only ever used from the main actor here.
@preconcurrency import ScreenCaptureKit
import VideoToolbox

/// "Wings on the notch": the optional look in which the wings rest either side of the display's
/// camera cutout instead of on the composer, and move aside as macOS widens its island there.
/// Off unless the owner turns it on.
@MainActor
enum NotchMode {
    static let key = "wingsOnNotch"

    /// `--notch` turns the mode on for one run and `--no-notch` turns it off, without saving,
    /// for tests. Choosing a style in Settings replaces either.
    private static var override: Bool? = {
        let arguments = CommandLine.arguments
        if arguments.contains("--notch") { return true }
        if arguments.contains("--no-notch") { return false }
        return nil
    }()

    static var isOn: Bool {
        get { override ?? UserDefaults.standard.bool(forKey: key) }
        set {
            override = nil
            UserDefaults.standard.set(newValue, forKey: key)
        }
    }
}

/// Where the wings sit on the notch. Pure geometry, so the app and the frame-by-frame check in
/// FlightStrip place them identically.
enum NotchLayout {
    /// Reserve the menu-bar space used by the system indicators without photographing
    /// the screen. The right-hand recording bubble is separate when both are active.
    static func indicators(_ geometry: TopGeometry, microphone: Bool, recording: Bool) -> IslandReading {
        guard let band = geometry.cutoutBand, microphone || recording else { return .bare }
        let height = min(33, geometry.menuBarHeight)
        // The recording island is slightly left of centre. The larger microphone
        // pill shifts right, with a separate circle for simultaneous activity.
        let left = min(band.minX, band.midX - (microphone ? 65 : 59))
        let right = max(band.maxX, band.midX + (microphone ? 77 : 53)) + (microphone && recording ? height + 8 : 0)
        return .island(IslandMeasure(minX: left, maxX: right,
                                     centerY: geometry.frame.maxY - Tuning.pillCenterFromTop, height: height))
    }

    /// The wings at rest either side of the cutout, or either side of the island when macOS has
    /// widened it. With `micLive` (Wingsuit's own microphone is on) the right wing clears the
    /// privacy dot macOS shows beside the cutout. Nil on a screen with no cutout.
    static func restPose(geometry: TopGeometry, island: IslandMeasure?, micLive: Bool = false, art: WingArt) -> WingPose? {
        guard let band = geometry.cutoutBand else { return nil }
        var pose = geometry.restPose(art: art)
        if let island, island.width > band.width {
            // Each root just inside an end of the island, so no gap shows between them.
            pose.center.x = island.midX
            pose.rootGap = island.width - 2 * Tuning.rootOverlap
        }
        if micLive {
            // Only the right root moves: the left stays where it is, so the middle shifts by
            // half as much as the gap grows. This is worked out from Wingsuit's own state, never
            // from where the dot's window is: that window is the same kind of system window as
            // the pointer's, which an earlier version mistook for the island.
            let wanted = band.maxX - Tuning.rootOverlap + Tuning.privacyDotAllowance
            let extra = wanted - (pose.center.x + pose.rootGap / 2)
            if extra > 0 {
                pose.center.x += extra / 2
                pose.rootGap += extra
            }
        }
        return pose
    }

    static func landing(_ reading: IslandReading, geometry: TopGeometry, micLive: Bool, art: WingArt) -> WingPose? {
        let island: IslandMeasure? = if case .island(let size) = reading { size } else { nil }
        var pose = restPose(geometry: geometry, island: island, micLive: micLive, art: art)
        if reading == .expanded { pose?.opacity = 0 }
        return pose
    }

    /// How long the wings take to move out or in as the island changes width.
    static let glideDuration: Double = 0.24

    /// FlightOverlay also uses this when the composer moves or the island expands
    /// during takeoff. Ease both axes and visibility together to avoid a one-frame jump.
    static func glide(from: WingPose, to: WingPose, elapsed: Double) -> WingPose {
        let eased = easeOut(CGFloat(min(max(elapsed / glideDuration, 0), 1)))
        var pose = to
        pose.center.x = lerp(from.center.x, to.center.x, eased)
        pose.center.y = lerp(from.center.y, to.center.y, eased)
        pose.rootGap = lerp(from.rootGap, to.rootGap, eased)
        pose.opacity = lerp(from.opacity, to.opacity, eased)
        return pose
    }

    /// A box around one wing's root, relative to the root, that holds the wing in every posture
    /// a mood can give it. The window for that wing is this big and no bigger, so it covers as
    /// little of the menu bar and the island as it can.
    static func wingBox(art: WingArt, side: WingSide, height: CGFloat, restLift: CGFloat) -> CGRect {
        let wing = side == .left ? art.left : art.right
        let width = height * wing.aspect
        let corners = [
            CGPoint(x: -wing.anchor.x * width, y: -wing.anchor.y * height),
            CGPoint(x: (1 - wing.anchor.x) * width, y: -wing.anchor.y * height),
            CGPoint(x: -wing.anchor.x * width, y: (1 - wing.anchor.y) * height),
            CGPoint(x: (1 - wing.anchor.x) * width, y: (1 - wing.anchor.y) * height),
        ]
        let range = WingMood.liftRange
        var box = CGRect.null
        for step in 0...16 {
            // The same angles WingRig gives each wing, across every lift and rock a mood uses.
            let lift = restLift + lerp(range.lowerBound, range.upperBound, CGFloat(step) / 16)
            let angle = side == .left ? -lift : lift
            for corner in corners {
                let x = corner.x * cos(angle) - corner.y * sin(angle)
                let y = corner.x * sin(angle) + corner.y * cos(angle)
                box = box.union(CGRect(x: x, y: y, width: 0, height: 0))
            }
        }
        return box.insetBy(dx: -3, dy: -3).integral
    }

    /// Each wing's outline: the points of its artwork that can be the highest, whatever the
    /// angle, relative to its root, in wing heights with y up. Worked out once per artwork.
    struct WingOutline: Sendable {
        var left: [CGPoint]
        var right: [CGPoint]
    }

    static func outline(of art: WingArt) -> WingOutline {
        WingOutline(left: outline(of: art.left), right: outline(of: art.right))
    }

    /// The topmost and bottommost opaque pixel of each column and the outermost of each row, at
    /// a small size. Every corner of the wing's convex outline is among them, so they give its
    /// highest point at any angle.
    private static func outline(of wing: WingImage) -> [CGPoint] {
        let height = 64
        let width = max(1, Int((CGFloat(height) * wing.aspect).rounded()))
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(wing.image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return [] }
        // Row 0 is the top of the picture.
        func opaque(_ x: Int, _ y: Int) -> Bool { bytes[(y * width + x) * 4 + 3] > 24 }
        func point(_ x: Int, _ y: Int) -> CGPoint {
            CGPoint(x: ((CGFloat(x) + 0.5) / CGFloat(width) - wing.anchor.x) * wing.aspect,
                    y: (1 - (CGFloat(y) + 0.5) / CGFloat(height)) - wing.anchor.y)
        }
        var points: [CGPoint] = []
        for x in 0..<width {
            if let top = (0..<height).first(where: { opaque(x, $0) }) { points.append(point(x, top)) }
            if let bottom = (0..<height).last(where: { opaque(x, $0) }) { points.append(point(x, bottom)) }
        }
        for y in 0..<height {
            if let left = (0..<width).first(where: { opaque($0, y) }) { points.append(point(left, y)) }
            if let right = (0..<width).last(where: { opaque($0, y) }) { points.append(point(right, y)) }
        }
        return points
    }

    /// How far below the top of the screen the highest wing tip stays.
    static let tipMargin: CGFloat = 2

    /// The wings lowered just enough that no tip goes past the top of the screen. At rest and in
    /// most postures they already fit and nothing changes; a raised posture (approval, the top of
    /// a beat) dips the roots by the few points it would otherwise lose off the top.
    static func keepingTipsOnScreen(_ pose: WingPose, outline: WingOutline, geometry: TopGeometry) -> WingPose {
        var highest = -CGFloat.infinity
        for (points, angle) in [(outline.left, -(pose.lift + pose.tilt)), (outline.right, pose.lift - pose.tilt)] {
            let (sine, cosine) = (sin(angle), cos(angle))
            for point in points {
                highest = max(highest, (point.x * sine + point.y * cosine) * pose.wingHeight)
            }
        }
        var lowered = pose
        lowered.center.y = min(pose.center.y, geometry.frame.maxY - tipMargin - highest)
        return lowered
    }

    /// The window level that keeps the wings above MenuBarAgent's island, read from the live
    /// window list. Only the layer of MenuBarAgent's windows is read, never a position: where the
    /// island is comes from its pixels alone (an earlier version took the pointer's own small
    /// window for the island, and the wings followed the mouse).
    static func level() -> NSWindow.Level {
        var level = NSWindow.Level.notchWings
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return level
        }
        let island = windows
            .filter { ($0[kCGWindowOwnerName as String] as? String) == "MenuBarAgent" }
            .compactMap { $0[kCGWindowLayer as String] as? Int }
            .max()
        if let island, island >= level.rawValue { level = NSWindow.Level(rawValue: island + 1) }
        debugLog("notch: MenuBarAgent's highest window at layer \(island.map(String.init) ?? "none"), wings at \(level.rawValue)")
        return level
    }
}

/// The wings resting on the notch: one small window per wing, each just big enough for its wing
/// in every posture, so the menu bar and the island between them still take their own clicks.
/// The wings follow the island as it widens and narrows, and hold a posture for each mood.
@MainActor
final class NotchPerch: NSObject {
    private final class ClickView: NSView {
        var onClick: (() -> Void)?
        override func mouseDown(with event: NSEvent) { onClick?() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    }

    private struct Wing {
        let panel: OverlayPanel
        let view: ClickView
        let rig: WingRig
        /// Around the root, from `NotchLayout.wingBox`.
        let box: CGRect
    }

    let geometry: TopGeometry
    private let art: WingArt
    private var wings: [WingSide: Wing] = [:]
    private var link: CADisplayLink?
    /// The last geometry actually applied to both wings, including their lift and opacity.
    private(set) var currentPose: WingPose
    private var departing = false
    /// The resting pose beside the island as it is now, at the resting angle.
    private var base: WingPose
    private var glide: (from: WingPose, to: WingPose, start: Double)?
    private var fade: (from: CGFloat, to: CGFloat, start: Double)?
    private var opacity: CGFloat = 1
    private var clock: MoodClock
    private let outline: NotchLayout.WingOutline
    /// The island as last measured, nil when the cutout is bare.
    private var island: IslandMeasure?
    /// Whether Wingsuit's own microphone is on, so the privacy dot is showing.
    private var micLive = false

    var onClick: (() -> Void)? {
        didSet { for wing in wings.values { wing.view.onClick = onClick } }
    }

    init(art: WingArt, screen: NSScreen, geometry: TopGeometry, pose: WingPose, mood: WingMood,
         island: IslandMeasure? = nil, micLive: Bool = false) {
        self.art = art
        self.geometry = geometry
        base = pose
        currentPose = pose
        opacity = pose.opacity
        self.island = island
        self.micLive = micLive
        outline = NotchLayout.outline(of: art)
        clock = MoodClock(mood: mood, at: CACurrentMediaTime())
        super.init()
        let level = NotchLayout.level()
        for side in WingSide.allCases {
            let box = NotchLayout.wingBox(art: art, side: side, height: pose.wingHeight, restLift: pose.lift)
            let panel = OverlayPanel(frame: box, clickThrough: pose.opacity == 0, allowsKey: false)
            panel.level = level
            let view = ClickView(frame: CGRect(origin: .zero, size: box.size))
            view.wantsLayer = true
            let rig = WingRig(art: art, contentsScale: screen.backingScaleFactor)
            rig.showOnly(side)
            view.layer?.addSublayer(rig.root)
            panel.contentView = view
            wings[side] = Wing(panel: panel, view: view, rig: rig, box: box)
        }
        draw(at: CACurrentMediaTime())
    }

    /// The windows the wings are in, so actions never click them.
    var frames: [CGRect] { wings.values.filter { $0.panel.isVisible }.map(\.panel.frame) }

    /// Keep the departing pair still while the microphone stops, the island shrinks,
    /// and the Dock is measured. The overlay starts from the last drawn frame.
    func freezeForDeparture() {
        guard !departing else { return }
        departing = true
        link?.invalidate()
        link = nil
        glide = nil
        fade = nil
        for wing in wings.values { wing.panel.ignoresMouseEvents = true }
    }

    func show() {
        guard !departing else { return }
        draw(at: CACurrentMediaTime())
        for wing in wings.values { wing.panel.orderFrontRegardless() }
        run()
    }

    func hide() {
        link?.invalidate()
        link = nil
        for wing in wings.values { wing.panel.orderOut(nil) }
    }

    /// Changes the posture. `restart` begins the same mood again: a new action gets a new beat.
    func setMood(_ mood: WingMood, restart: Bool = false) {
        guard !departing else { return }
        clock.set(mood, at: CACurrentMediaTime(), restart: restart)
        run()
    }

    /// Moves the wings to the ends of the island as it is now, gliding there; steps them out of
    /// the way while it is opened into a panel.
    func follow(_ reading: IslandReading) {
        guard !departing else { return }
        let now = CACurrentMediaTime()
        switch reading {
        case .expanded:
            fadeTo(0, at: now)
        case .bare:
            fadeTo(1, at: now)
            island = nil
            retarget(at: now)
        case .island(let measure):
            fadeTo(1, at: now)
            island = measure
            retarget(at: now)
        }
        run()
    }

    /// Moves the right wing clear of the privacy dot while Wingsuit's microphone is on, and
    /// back when it is off.
    func setMicLive(_ live: Bool) {
        guard !departing, live != micLive else { return }
        micLive = live
        retarget(at: CACurrentMediaTime())
        run()
    }

    /// Glides from wherever the wings are to the resting place for the island and microphone
    /// as they are now. A new target mid-glide starts from where the wings have got to.
    private func retarget(at now: Double) {
        guard var target = NotchLayout.restPose(geometry: geometry, island: island, micLive: micLive, art: art) else { return }
        target.lift = base.lift
        // Compare destinations, so another reading cannot restart an identical glide.
        guard abs(target.center.x - base.center.x) > 0.5 || abs(target.rootGap - base.rootGap) > 0.5 else { return }
        glide = (glidedBase(at: now), target, now)
        base = target
    }

    private func fadeTo(_ value: CGFloat, at now: Double) {
        guard fade?.to != value else { return }
        let current = fadedOpacity(at: now)
        guard abs(current - value) > 0.01 || fade != nil else { return }
        fade = (current, value, now)
        // A hidden wing takes no clicks; the island beneath gets them.
        for wing in wings.values { wing.panel.ignoresMouseEvents = value == 0 }
    }

    // MARK: - Drawing

    static let fadeDuration: Double = 0.16

    private func glidedBase(at time: Double) -> WingPose {
        guard let glide else { return base }
        return NotchLayout.glide(from: glide.from, to: glide.to, elapsed: time - glide.start)
    }

    private func fadedOpacity(at time: Double) -> CGFloat {
        guard let fade else { return opacity }
        let u = CGFloat(min(max((time - fade.start) / Self.fadeDuration, 0), 1))
        return lerp(fade.from, fade.to, u)
    }

    private func pose(at time: Double) -> WingPose {
        var pose = glidedBase(at: time)
        let motion = clock.motion(at: time)
        pose.lift += motion.lift
        pose.tilt = motion.tilt
        pose.opacity = fadedOpacity(at: time)
        return NotchLayout.keepingTipsOnScreen(pose, outline: outline, geometry: geometry)
    }

    func draw(at time: Double) {
        guard !departing else { return }
        let pose = pose(at: time)
        currentPose = pose
        for (side, wing) in wings {
            let root = CGPoint(x: pose.center.x + (side == .left ? -1 : 1) * pose.rootGap / 2, y: pose.center.y)
            let frame = wing.box.offsetBy(dx: root.x, dy: root.y)
            if wing.panel.frame != frame { wing.panel.setFrame(frame, display: false) }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            wing.rig.root.frame = wing.view.bounds
            CATransaction.commit()
            wing.rig.apply(pose, origin: frame.origin)
        }
        if let glide, time - glide.start >= NotchLayout.glideDuration { self.glide = nil }
        if let fade, time - fade.start >= Self.fadeDuration {
            opacity = fade.to
            self.fade = nil
        }
    }

    private func isMoving(at time: Double) -> Bool {
        glide != nil || fade != nil || clock.isMoving(at: time)
    }

    /// Runs the display link while anything moves, and stops it when all is still, so a resting
    /// pair costs nothing.
    private func run() {
        guard link == nil, let view = wings[.left]?.view, wings[.left]?.panel.isVisible == true else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard self.link === link else { return }
        let time = max(link.targetTimestamp, CACurrentMediaTime())
        draw(at: time)
        if !isMoving(at: time) {
            link.invalidate()
            self.link = nil
        }
    }
}

/// Ignore tiny changes in the sampled black rim. Move outward immediately to clear
/// an activity, but confirm a disappearing bubble or panel with one more frame.
struct IslandStability {
    private(set) var current: IslandReading?
    private(set) var pending: IslandReading?

    init(_ initial: IslandReading? = nil) { current = initial }

    private func sameEdges(_ a: IslandReading, _ b: IslandReading?) -> Bool {
        if case .island(let lhs) = a, case .island(let rhs)? = b {
            return abs(lhs.minX - rhs.minX) <= 2 && abs(lhs.maxX - rhs.maxX) <= 2
        }
        return a == b
    }

    mutating func accept(_ next: IslandReading) -> Bool {
        guard !sameEdges(next, current) else {
            pending = nil
            return false
        }
        let shrinking: Bool = switch (current, next) {
        case (.expanded?, _), (.island?, .bare): true
        case (.island(let old)?, .island(let new)): new.width < old.width - 8
        default: false
        }
        if shrinking, !sameEdges(next, pending) {
            pending = next
            return false
        }
        pending = nil
        current = next
        return true
    }
}

/// One cropped stream for the life of the perch. Starting a new capture for each
/// sample makes the recording indicator compete with the mic. Only the measured
/// edges leave the serial queue. No images enter conversation or task history.
private final class IslandFrames: NSObject, SCStreamOutput, SCStreamDelegate {
    let strip: CGRect
    let band: CGRect
    let readings = AsyncStream<IslandReading>.makeStream(bufferingPolicy: .bufferingNewest(1))

    init(strip: CGRect, band: CGRect) {
        self.strip = strip
        self.band = band
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        readings.continuation.finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int, status == SCFrameStatus.complete.rawValue,
              let buffer = sample.imageBuffer else { return }
        var image: CGImage?
        guard VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &image) == noErr, let image else { return }
        readings.continuation.yield(IslandGauge.read(image, strip: strip, band: band))
    }
}

@MainActor
final class IslandWatch {
    private var task: Task<Void, Never>?
    private var confirm: Task<Void, Never>?
    private var target: (displayID: CGDirectDisplayID, geometry: TopGeometry, onReading: (IslandReading) -> Void)?
    private var stability = IslandStability()
    private var paused = false
    private var observers: [NSObjectProtocol] = []

    var isWatching: Bool { target != nil }
    var current: IslandReading? { stability.current }

    /// Dock measurement normally covers stream startup. Bound the extra wait
    /// when the system is slow so a missing first frame cannot stall launch.
    func waitForFirstFrame() async {
        let deadline = ContinuousClock.now + .milliseconds(140)
        while isWatching, current == nil, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(8))
        }
    }

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for (name, asleep) in [
            (NSWorkspace.screensDidSleepNotification, true),
            (NSWorkspace.sessionDidResignActiveNotification, true),
            (NSWorkspace.screensDidWakeNotification, false),
            (NSWorkspace.sessionDidBecomeActiveNotification, false),
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setPaused(asleep) }
            })
        }
    }

    /// Starts looking; `onReading` hears each change. `initial` is a reading already taken, so
    /// the first look only reports a change from it.
    func start(displayID: CGDirectDisplayID, geometry: TopGeometry, initial: IslandReading? = nil,
               onReading: @escaping (IslandReading) -> Void) {
        stop()
        guard geometry.cutoutBand != nil else { return }
        target = (displayID, geometry, onReading)
        stability = IslandStability(initial)
        if !paused { loop() }
    }

    func stop() {
        target = nil
        stability = IslandStability()
        halt()
    }

    private func halt() {
        task?.cancel()
        task = nil
        confirm?.cancel()
        confirm = nil
        stability = IslandStability(stability.current)
    }

    /// Rests while the displays sleep or the session is not in front, and picks up again after,
    /// but only if it was watching.
    private func setPaused(_ asleep: Bool) {
        guard asleep != paused else { return }
        paused = asleep
        if asleep {
            halt()
        } else if target != nil, task == nil {
            loop()
        }
    }

    private func loop() {
        guard let target, let band = target.geometry.cutoutBand else { return }
        let frame = target.geometry.frame
        let strip = IslandGauge.strip(frame: frame, band: band)
        let queue = DispatchQueue(label: "Wingsuit.notch", qos: .utility)
        task = Task { [weak self] in
            var delay = 1
            while !Task.isCancelled {
                guard ScreenEyes.isAllowed else {
                    self?.stop()
                    target.onReading(.bare)
                    return
                }
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    try Task.checkCancellation()
                    guard let display = content.displays.first(where: { $0.displayID == target.displayID }) else {
                        throw ScreenEyes.Problem.noDisplay
                    }
                    let ours = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
                    let filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
                    let config = SCStreamConfiguration()
                    config.sourceRect = IslandGauge.source(of: strip, frame: frame)
                    config.width = Int(strip.width)
                    config.height = Int(strip.height)
                    config.showsCursor = false
                    config.capturesAudio = false
                    config.queueDepth = 3
                    config.minimumFrameInterval = CMTime(value: 1, timescale: 12)
                    let frames = IslandFrames(strip: strip, band: band)
                    let stream = SCStream(filter: filter, configuration: config, delegate: frames)
                    try stream.addStreamOutput(frames, type: .screen, sampleHandlerQueue: queue)
                    try await stream.startCapture()
                    for await reading in frames.readings.stream {
                        guard !Task.isCancelled else { break }
                        delay = 1
                        self?.receive(reading)
                    }
                    try? await stream.stopCapture()
                } catch {
                    if Task.isCancelled { return }
                }
                try? await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 30)
            }
        }
    }

    private func receive(_ reading: IslandReading) {
        confirm?.cancel()
        if stability.accept(reading) {
            target?.onReading(reading)
        } else if stability.pending != nil {
            // A static strip may not deliver a second frame. Allow a transient
            // redraw to settle, then confirm the change unless superseded.
            confirm = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                if self?.stability.accept(reading) == true { self?.target?.onReading(reading) }
            }
        }
    }
}
