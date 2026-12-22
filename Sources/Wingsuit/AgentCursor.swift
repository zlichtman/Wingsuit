import AppKit
import ApplicationServices
import SwiftUI

/// Whether Wingsuit may operate other apps. On macOS 27.3 and later the owner allows it app by app
/// (System & App Protection Override, "Choose Apps"), or for every app; before that, Accessibility
/// covers every app at once. Only the owner can grant it.
enum ControlAccess {
    /// True when Wingsuit may control at least one app. `AXIsProcessTrusted` answers exactly that
    /// on 27.3 (true for every app, or when at least one app may have been allowed), and on earlier
    /// systems it is the one switch for all apps.
    static var isAllowed: Bool { AXIsProcessTrusted() }

    /// Whether Wingsuit may control the app with this bundle identifier now. macOS calls the answer
    /// advisory and it can change at any moment, so it is asked again rather than remembered as no.
    static func allows(_ bundleID: String) -> Bool {
        if #available(macOS 27.3, *) {
            let options = [kAXTrustedCheckOptionTargetBundleIdentifier as String: bundleID] as CFDictionary
            return AXIsProcessTrustedWithOptions(options)
        }
        return AXIsProcessTrusted()
    }

    /// The system prompt is asynchronous. Check the requested apps individually,
    /// since the owner might already allow Wingsuit to use a different app.
    @MainActor
    static func request(_ bundleIDs: [String]) -> Bool {
        guard !bundleIDs.isEmpty else { return false }
        var options: [String: Any] = ["AXTrustedCheckOptionPrompt": true]
        if #available(macOS 27.3, *) {
            options[kAXTrustedCheckOptionTargetBundleIdentifier as String] = bundleIDs
        }
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        return bundleIDs.allSatisfy(allows)
    }
}

/// One glide of the agent cursor: from a point to a point, starting at a moment, over a time.
/// The view works out where the cursor is on every display frame, so a glide can be retargeted
/// or finished early (snapped) at any moment without waiting for an animation to end.
struct CursorGlide: Equatable {
    var from: CGPoint
    var to: CGPoint
    /// Seconds since the reference date, as `Date.timeIntervalSinceReferenceDate`.
    var start: TimeInterval
    var duration: TimeInterval

    var end: TimeInterval { start + duration }

    /// Where the cursor is at `time`: quick to start, settling at the end.
    func point(at time: TimeInterval) -> CGPoint {
        let t = duration <= 0 ? 1 : min(max((time - start) / duration, 0), 1)
        let eased = 1 - pow(1 - t, 3)
        return CGPoint(x: from.x + (to.x - from.x) * eased, y: from.y + (to.y - from.y) * eased)
    }
}

/// What the agent cursor is doing, for the view to draw.
@MainActor
@Observable
final class AgentCursorModel {
    /// Where the tip of the cursor rests, or is heading, in the overlay's own coordinates (top
    /// left origin).
    var tip = CGPoint.zero
    /// The glide under way, if any.
    var glide: CursorGlide?
    /// Which way Valkyrie points, in radians, clockwise from its drawn up-left pose. It turns
    /// toward each glide in 85 ms and holds the last angle on arrival.
    var heading: Double = 0
    var visible = false
    /// Counted up for each click, so each one draws its own ripple.
    var clicks = 0
    var pressed = false
    /// Show an upright I-beam while typing.
    var typing = false
    /// Show a small square just before the stopped cursor fades.
    var stopped = false
    var art: WingArt?

    /// Where the tip is at `time` (seconds since the reference date).
    func position(at time: TimeInterval) -> CGPoint {
        glide?.point(at: time) ?? tip
    }
}

/// Wingsuit's own cursor: a cobalt pointer with a pale edge, drawn above every app so
/// the owner always sees where Wingsuit is working. It is only a drawing: it does not move the
/// owner's pointer and clicks nothing by itself. Wingsuit's own windows are left out of every
/// picture of the screen, so models never see it.
///
/// Its animation never holds up an action: `glide` sets off
/// and returns at once, and `snap` finishes whatever distance is left within 40 ms, so the cursor
/// is on the spot when the event lands.
@MainActor
final class AgentCursor {
    let model = AgentCursorModel()
    private var panel: OverlayPanel?
    private var screenFrame = CGRect.zero
    /// Counts glides, so a glide that was replaced does not clear its successor when it ends.
    private var glides = 0

    /// The longest a snap takes.
    static let snapTime: TimeInterval = 0.04

    init(art: WingArt?) {
        model.art = art
    }

    private static var now: TimeInterval { Date().timeIntervalSinceReferenceDate }

    /// Shows the cursor at `point` (AppKit global coordinates) on the screen that holds it.
    func appear(at point: CGPoint) {
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main ?? NSScreen.screens[0]
        if panel == nil || screenFrame != screen.frame {
            panel?.orderOut(nil)
            let panel = OverlayPanel(frame: screen.frame, clickThrough: true, allowsKey: false)
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.aboveMenuBar.rawValue + 1)
            panel.contentView = NSHostingView(rootView: AgentCursorView(model: model))
            self.panel = panel
            screenFrame = screen.frame
        }
        glides += 1
        model.glide = nil
        if !model.visible {
            model.heading = 0
        }
        model.tip = local(point)
        panel?.orderFrontRegardless()
        model.stopped = false
        withAnimation(.easeOut(duration: 0.12)) { model.visible = true }
    }

    /// Begin the glide without blocking the main thread.
    func glide(to point: CGPoint) {
        let target = local(point)
        let now = Self.now
        if let glide = model.glide, glide.end > now, Self.near(glide.to, target) { return }
        let from = model.position(at: now)
        let distance = hypot(target.x - from.x, target.y - from.y)
        guard distance > 0.5 else {
            settle(at: target)
            return
        }
        let duration = PointerPace.saved().duration(distance: distance)
        start(CursorGlide(from: from, to: target, start: now, duration: duration))
    }

    /// Makes sure the cursor reaches `point` within 40 ms: whatever is left of the glide there is
    /// covered at once. Returns at once; call it just before the event is posted.
    func snap(to point: CGPoint) {
        let target = local(point)
        let now = Self.now
        guard let glide = model.glide, glide.end - now > Self.snapTime else {
            if model.glide == nil, !Self.near(model.tip, target) { settle(at: target) }
            return
        }
        start(CursorGlide(from: glide.point(at: now), to: target, start: now, duration: Self.snapTime))
    }

    /// Used for previews and optional slower pointer travel.
    func arrival() async {
        guard let glide = model.glide else { return }
        let left = glide.end - Self.now
        if left > 0 { try? await Task.sleep(for: .seconds(left)) }
    }

    /// Glides to `point` and waits until it is there.
    func move(to point: CGPoint) async {
        glide(to: point)
        await arrival()
    }

    /// Shows a click where the cursor is, a quick press and a ring, and returns at once: called
    /// as the event is posted, so the ring plays as it lands.
    func press() {
        withAnimation(.easeOut(duration: 0.06)) { model.pressed = true }
        model.clicks += 1
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(70))
            guard let self else { return }
            withAnimation(.easeOut(duration: 0.12)) { self.model.pressed = false }
        }
    }

    /// Shows a click and waits for it to play.
    func click() async {
        press()
        try? await Task.sleep(for: .milliseconds(130))
    }

    /// Shows a drag from where the cursor is to `point`, held down the whole way.
    func drag(to point: CGPoint) async {
        withAnimation(.easeOut(duration: 0.06)) { model.pressed = true }
        try? await Task.sleep(for: .milliseconds(60))
        await move(to: point)
        withAnimation(.spring(duration: 0.2, bounce: 0.3)) { model.pressed = false }
        model.clicks += 1
    }

    func setTyping(_ typing: Bool) {
        withAnimation(.easeOut(duration: 0.10)) { model.typing = typing }
    }

    /// Shows the stopped mark for a moment, then fades.
    func stopped() {
        guard model.visible else { return }
        model.typing = false
        model.pressed = false
        model.stopped = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            self?.disappear()
        }
    }

    func disappear() {
        withAnimation(.easeIn(duration: 0.15)) { model.visible = false }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard let self, !self.model.visible else { return }
            self.model.stopped = false
            self.panel?.orderOut(nil)
        }
    }

    /// A short tour, so the owner can see the cursor before it does real work: it glides between
    /// a few points of the screen, clicks, drags and types, without touching anything.
    func tour(from start: CGPoint) async {
        let frame = (NSScreen.screens.first { $0.frame.contains(start) } ?? NSScreen.main ?? NSScreen.screens[0]).visibleFrame
        appear(at: start)
        try? await Task.sleep(for: .milliseconds(150))
        let points = [
            CGPoint(x: frame.minX + frame.width * 0.18, y: frame.maxY - frame.height * 0.22),
            CGPoint(x: frame.minX + frame.width * 0.78, y: frame.maxY - frame.height * 0.30),
            CGPoint(x: frame.minX + frame.width * 0.62, y: frame.maxY - frame.height * 0.72),
        ]
        for point in points {
            await move(to: point)
            await click()
        }
        await drag(to: CGPoint(x: frame.minX + frame.width * 0.30, y: frame.maxY - frame.height * 0.66))
        setTyping(true)
        try? await Task.sleep(for: .milliseconds(700))
        setTyping(false)
        await move(to: start)
        disappear()
    }

    /// Starts a glide, and clears it once it has ended unless another has taken its place.
    private func start(_ glide: CursorGlide) {
        glides += 1
        let number = glides
        let heading = ValkyrieHeading.next(from: glide.from, to: glide.to, current: model.heading)
        if heading != model.heading {
            withAnimation(.easeOut(duration: ValkyrieHeading.turnTime)) { model.heading = heading }
        }
        model.glide = glide
        model.tip = glide.to
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(glide.duration + 0.02))
            guard let self, self.glides == number else { return }
            self.model.glide = nil
        }
    }

    /// Puts the cursor at a point with no glide.
    private func settle(at target: CGPoint) {
        glides += 1
        model.glide = nil
        model.tip = target
    }

    private static func near(_ a: CGPoint, _ b: CGPoint) -> Bool {
        abs(a.x - b.x) < 0.5 && abs(a.y - b.y) < 0.5
    }

    /// AppKit global coordinates (bottom left origin) to the overlay's (top left origin).
    private func local(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x - screenFrame.minX, y: screenFrame.maxY - point.y)
    }
}

/// Valkyrie turns around its pointing tip during each glide.
struct AgentCursorView: View {
    @Bindable var model: AgentCursorModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        // Redrawn every display frame while a glide is under way, and not otherwise.
        TimelineView(.animation(paused: model.glide == nil)) { context in
            let tip = model.position(at: context.date.timeIntervalSinceReferenceDate)
            valkyrie(at: tip)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }

    /// The click ring stays centred on the tip. Status marks remain upright behind the shaft.
    private func valkyrie(at tip: CGPoint) -> some View {
        let pivot = ValkyrieHeading.pivot
        let anchor = UnitPoint(x: pivot.x / 32, y: pivot.y / 32)
        let turn = reduceMotion ? 0 : model.heading
        return ZStack(alignment: .topLeading) {
            Color.clear
            ZStack(alignment: .topLeading) {
                ClickRing(trigger: model.clicks, still: reduceMotion)
                ValkyrieGlyph()
                    .rotationEffect(.radians(turn), anchor: anchor)
                    .scaleEffect(model.pressed ? 0.90 : 1, anchor: anchor)
                    .shadow(color: Color.black.opacity(0.30), radius: 1.4, y: 1.25)
                    .offset(x: -pivot.x, y: -pivot.y)
                if model.typing || model.stopped {
                    valkyrieStatus
                        .offset(x: 37 * cos(turn + .pi / 4) - 5, y: 37 * sin(turn + .pi / 4) - 6)
                        .transition(.opacity)
                }
            }
            .offset(x: tip.x, y: tip.y)
            .opacity(model.visible ? 1 : 0)
        }
    }

    private var valkyrieStatus: some View {
        ZStack {
            if model.stopped {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Theme.cobalt)
                    .overlay(RoundedRectangle(cornerRadius: 1).stroke(Theme.ink, lineWidth: 1.5))
                    .frame(width: 7, height: 7)
            } else {
                UprightIBeam().stroke(Theme.ink, style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                    .overlay(UprightIBeam().stroke(Theme.cobalt, style: StrokeStyle(lineWidth: 1.6, lineCap: .round)))
            }
        }
        .frame(width: 10, height: 12)
    }
}

private struct ValkyrieGlyph: View {
    var body: some View {
        SwiftUI.Canvas { context, _ in
            context.withCGContext { cg in ValkyrieDrawing.render(in: cg) }
        }
        .frame(width: 32, height: 32)
    }
}

/// One ring per click, behind the tip: lavender under cobalt, radius 4 to 15 over 260 ms, fading
/// over its last 180 ms. With Reduce Motion, a still ring for 120 ms.
private struct ClickRing: View {
    let trigger: Int
    let still: Bool

    var body: some View {
        if still {
            KeyframeAnimator(initialValue: Ring(radius: 8.5, opacity: 0), trigger: trigger) { ring($0) } keyframes: { _ in
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0.92, duration: 0.001)
                    LinearKeyframe(0.92, duration: 0.12)
                    LinearKeyframe(0, duration: 0.001)
                }
            }
        } else {
            KeyframeAnimator(initialValue: Ring(radius: 4, opacity: 0), trigger: trigger) { ring($0) } keyframes: { _ in
                KeyframeTrack(\.radius) {
                    LinearKeyframe(4, duration: 0.001)
                    CubicKeyframe(15, duration: 0.26)
                }
                KeyframeTrack(\.opacity) {
                    LinearKeyframe(0.92, duration: 0.001)
                    LinearKeyframe(0.92, duration: 0.08)
                    LinearKeyframe(0, duration: 0.18)
                }
            }
        }
    }

    private func ring(_ ring: Ring) -> some View {
        ZStack {
            Circle().stroke(Theme.ink, lineWidth: 2.75)
            Circle().stroke(Theme.cobalt, lineWidth: 1.25)
        }
        .frame(width: ring.radius * 2, height: ring.radius * 2)
        .offset(x: -ring.radius, y: -ring.radius)
        .opacity(trigger == 0 ? 0 : ring.opacity)
    }

    struct Ring {
        var radius: CGFloat
        var opacity: Double
    }
}

/// Valkyrie's typing mark, drawn upright in a 10 by 12 point frame.
private struct UprightIBeam: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: 5, y: 2))
        path.addLine(to: CGPoint(x: 5, y: 10))
        for y: CGFloat in [2, 10] {
            path.move(to: CGPoint(x: 2.5, y: y))
            path.addLine(to: CGPoint(x: 7.5, y: y))
        }
        return path
    }
}

/// Positive rotations are clockwise in the overlay's top-left coordinate system.
enum ValkyrieHeading {
    static let pivot = CGPoint(x: 2, y: 2)
    static let turnTime = 0.085

    /// The illustration points up-left at zero. Unwrap across ±π for the shorter turn.
    static func next(from start: CGPoint, to end: CGPoint, current: Double) -> Double {
        let dx = Double(end.x - start.x), dy = Double(end.y - start.y)
        guard hypot(dx, dy) >= 3 else { return current }
        let delta = atan2(dy, dx) + 3 * .pi / 4 - current
        return current + atan2(sin(delta), cos(delta))
    }
}


/// The Valkyrie drawing (design/valkyrie): a 32-point artboard with the tip at (2, 2).
enum ValkyrieDrawing {

    private enum Paint {
        case cobalt, navy, rim, light, lilac, blue, ice, deep
        var values: [Int] {
            switch self {
            case .cobalt: [0x1118D9]
            case .navy: [0x10136C]
            case .rim: [0xF5F5FF]
            case .light: [0xFFFFFF]
            case .lilac: [0xBAC3FF]
            case .blue: [0x647CFF, 0x2C3BF4, 0x1118D9, 0x120987]
            case .ice: [0xFFFFFF, 0xF2F2FF, 0xB8C6FF, 0x899BFF]
            case .deep: [0x3445FA, 0x140EAA, 0x0E116C]
            }
        }
        var colors: [CGColor] {
            let space = CGColorSpace(name: CGColorSpace.sRGB)!
            return values.map { rgb in
                let channels = [16, 8, 0].map { CGFloat((rgb >> $0) & 255) / 255 }
                return CGColor(colorSpace: space, components: channels + [1])!
            }
        }
    }

    private enum Segment {
        case m(CGFloat, CGFloat), l(CGFloat, CGFloat), z
        case q(CGFloat, CGFloat, CGFloat, CGFloat)
        case c(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat, CGFloat)
    }

    /// A 32-point artboard with the tip at (2, 2). The caller supplies a top-left origin.
    static func render(in cg: CGContext) {
        cg.saveGState()
        defer { cg.restoreGState() }
        cg.setLineJoin(.round)
        cg.setLineCap(.round)
        func draw(_ path: [Segment], _ fill: Paint?, _ stroke: Paint? = nil, _ width: CGFloat = 0) {
            let p = CGMutablePath()
            for segment in path {
                switch segment {
                case .m(let x, let y): p.move(to: .init(x: x, y: y))
                case .l(let x, let y): p.addLine(to: .init(x: x, y: y))
                case .q(let a, let b, let x, let y):
                    p.addQuadCurve(to: .init(x: x, y: y), control: .init(x: a, y: b))
                case .c(let a, let b, let c, let d, let x, let y):
                    p.addCurve(to: .init(x: x, y: y), control1: .init(x: a, y: b), control2: .init(x: c, y: d))
                case .z: p.closeSubpath()
                }
            }
            if let fill {
                let colors = fill.colors
                cg.addPath(p)
                if colors.count == 1 {
                    cg.setFillColor(colors[0])
                    cg.fillPath(using: .evenOdd)
                } else {
                    cg.saveGState()
                    cg.clip(using: .evenOdd)
                    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                              colors: colors as CFArray, locations: nil)!
                    let box = p.boundingBoxOfPath
                    cg.drawLinearGradient(gradient, start: CGPoint(x: 0, y: box.minY),
                                          end: CGPoint(x: 0, y: box.maxY), options: [])
                    cg.restoreGState()
                }
            }
            if let stroke {
                cg.setLineWidth(width)
                cg.setStrokeColor(stroke.colors[0])
                cg.addPath(p)
                cg.strokePath()
            }
        }
        draw([.m(12.3, 13), .c(15.2, 6, 21, 11.85, 29.8, 4), .q(29.35, 9.4, 24.95, 11.15), .l(28.1, 10.55), .q(26.9, 14.3, 22.8, 14.8), .l(24.9, 14.85), .q(23.8, 17.65, 18.75, 18.3), .z], nil, .rim, 3.3)
        draw([.m(12.3, 13), .c(15.2, 6, 21, 11.85, 29.8, 4), .q(29.35, 9.4, 24.95, 11.15), .l(28.1, 10.55), .q(26.9, 14.3, 22.8, 14.8), .l(24.9, 14.85), .q(23.8, 17.65, 18.75, 18.3), .z], .ice, .navy, 1)
        draw([.m(16.8, 12.55), .q(21.85, 12.6, 25.9, 10.65), .m(17.15, 14.5), .q(19.8, 15.85, 23.25, 14.65)], nil, .cobalt, 1.05)
        draw([.m(17, 11), .q(23.5, 11.3, 27.75, 7.8), .m(19, 13.8), .q(22.25, 14.05, 25.55, 12.2)], nil, .light, 0.84)
        draw([.m(13, 12.3), .c(6, 15.2, 11.85, 21, 4, 29.8), .q(9.4, 29.35, 11.15, 24.95), .l(10.55, 28.1), .q(14.3, 26.9, 14.8, 22.8), .l(14.85, 24.9), .q(17.65, 23.8, 18.3, 18.75), .z], nil, .rim, 3.3)
        draw([.m(13, 12.3), .c(6, 15.2, 11.85, 21, 4, 29.8), .q(9.4, 29.35, 11.15, 24.95), .l(10.55, 28.1), .q(14.3, 26.9, 14.8, 22.8), .l(14.85, 24.9), .q(17.65, 23.8, 18.3, 18.75), .z], .ice, .navy, 1)
        draw([.m(12.55, 16.8), .q(12.6, 21.85, 10.65, 25.9), .m(14.5, 17.15), .q(15.85, 19.8, 14.65, 23.25)], nil, .cobalt, 1.05)
        draw([.m(11, 17), .q(11.3, 23.5, 7.8, 27.75), .m(13.8, 19), .q(14.05, 22.25, 12.2, 25.55)], nil, .light, 0.84)
        draw([.m(3.7, 3.7), .l(19.4, 9.85), .q(20.35, 10.25, 19.35, 10.8), .l(15.4, 12.6), .l(24.85, 22.05), .q(25.35, 22.55, 24.85, 23.05), .l(23.05, 24.85), .q(22.55, 25.35, 22.05, 24.85), .l(12.6, 15.4), .l(10.8, 19.35), .q(10.25, 20.35, 9.85, 19.4), .z], nil, .rim, 3.3499999999999996)
        draw([.m(0.55, 0.55), .l(10, 4.4), .l(4.4, 10), .z], .rim)
        draw([.m(3.4, 3.4), .l(19.4, 9.85), .q(20.35, 10.25, 19.35, 10.8), .l(15.4, 12.6), .l(24.85, 22.05), .q(25.35, 22.55, 24.85, 23.05), .l(23.05, 24.85), .q(22.55, 25.35, 22.05, 24.85), .l(12.6, 15.4), .l(10.8, 19.35), .q(10.25, 20.35, 9.85, 19.4), .z], .blue, .navy, 1.05)
        draw([.m(2, 2), .l(8.9, 4.89), .l(4.89, 8.9), .z], .navy)
        draw([.m(4.05, 4.05), .l(23.9, 23.05), .l(22.55, 24.4), .l(12.5, 14.15), .l(10.5, 18.7), .z], .deep)
        draw([.m(6.3, 5.8), .l(16, 10.05), .m(13.8, 13.1), .l(23, 22.25)], nil, .lilac, 0.8)
    }
}
