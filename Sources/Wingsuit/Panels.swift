import AppKit
import QuartzCore

extension NSWindow.Level {
    /// Above the menu bar, so the wings can sit beside the cutout.
    static let aboveMenuBar = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 3)

    /// The wings on the notch, and their flight there. macOS draws the island around the camera
    /// cutout (now playing, the orange microphone dot, calls) inside one full-screen window that
    /// belongs to MenuBarAgent. On 2026-12-17 the window list put it at layer 26: above the menu
    /// bar (24) and status items (25), and only one below `aboveMenuBar` (27). The wings go
    /// well clear of it, at the top of the band below the menus that drop from the menu bar
    /// (101), so they are never covered by the island however macOS orders it, while an open
    /// menu, Control Center or the pointer still covers them. `NotchPerch` checks the live
    /// window list each time it shows and goes higher still if the island has moved up.
    static let notchWings = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue - 1)

    /// The composer.
    static let composer = aboveMenuBar

    /// The wings flying to and from the composer: one level below it, so from the first frame it
    /// shows they pass behind its glass, where its own wings sit. Ordering two windows of one level
    /// was not enough: the owner still saw the flying wings over the bar, flipping behind it as
    /// they handed over, and the window server reorders windows of one level as the app comes to
    /// the front. Still above the Dock, the menu bar and every other app's windows.
    static let barFlight = NSWindow.Level(rawValue: composer.rawValue - 1)
}

/// A borderless, transparent panel that never takes the app to the front.
final class OverlayPanel: NSPanel {
    private let allowsKey: Bool

    init(frame: CGRect, clickThrough: Bool, allowsKey: Bool) {
        self.allowsKey = allowsKey
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        // `isFloatingPanel` resets the level, so the level is set after it.
        isFloatingPanel = true
        level = .aboveMenuBar
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = clickThrough
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { allowsKey }
    override var canBecomeMain: Bool { false }

    /// AppKit would otherwise push a window out of the menu bar's area.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
}

/// The flight itself: a click-through panel over the whole screen for the half second it lasts.
@MainActor
final class FlightOverlay: NSObject {
    private let panel: OverlayPanel
    private let view: NSView
    private let rig: WingRig
    private let origin: CGPoint
    private var link: CADisplayLink?
    private var plan: FlightPlan?
    private var retarget: LandingMotion?
    private var startTime: CFTimeInterval = 0
    private var arrived = false
    private var onDeparture: (() -> Void)?
    private var onArrival: (() -> Void)?
    private var onFinish: ((WingPose) -> Void)?

    /// `level` is just below the composer's unless the wings are flying to or from the notch.
    init(art: WingArt, screen: NSScreen, level: NSWindow.Level = .barFlight) {
        origin = screen.frame.origin
        panel = OverlayPanel(frame: screen.frame, clickThrough: true, allowsKey: false)
        panel.level = level
        view = NSView(frame: CGRect(origin: .zero, size: screen.frame.size))
        view.wantsLayer = true
        rig = WingRig(art: art, contentsScale: screen.backingScaleFactor)
        super.init()
        panel.contentView = view
        rig.root.frame = view.bounds
        view.layer?.addSublayer(rig.root)
    }

    var isFlying: Bool { link != nil }

    func updateLanding(_ pose: WingPose) {
        guard isFlying, let plan, plan.direction == .up,
              (retarget?.to ?? plan.rest) != pose else { return }
        // New island readings can arrive during the last refresh. Never squeeze a
        // full change of width into a single frame or postpone landing indefinitely.
        let now = CACurrentMediaTime()
        guard now <= startTime + plan.total else { return }
        retarget = LandingMotion(start: now, from: plan.rest, to: pose)
    }

    /// Plays one flight. `onArrival` fires when the wings reach the end of the path, `onFinish`
    /// when they have also settled.
    /// `hold` keeps the wings still at the start for that long, while the Dock redraws its icon.
    func fly(_ plan: FlightPlan, hold: Double = 0, onDeparture: (() -> Void)? = nil,
             onArrival: @escaping () -> Void = {}, onFinish: @escaping (WingPose) -> Void) {
        cancel()
        retarget = nil
        self.plan = plan
        self.onDeparture = onDeparture
        self.onArrival = onArrival
        self.onFinish = onFinish
        arrived = false
        rig.apply(plan.pose(at: 0), origin: origin)
        panel.orderFrontRegardless()
        startTime = CACurrentMediaTime() + hold
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func cancel() {
        link?.invalidate()
        link = nil
        onArrival = nil
        onDeparture = nil
        onFinish = nil
        plan = nil
    }

    /// Puts the flying wings in front of whatever has just opened beneath them: for the flight to
    /// the notch, which passes over the composer.
    func bringToFront() {
        panel.orderFrontRegardless()
    }

    /// Lets the wings fade out where they are, then takes the overlay off screen. Used when they
    /// land in the Dock icon: the icon is restored first, and the fade covers however long the
    /// Dock takes to redraw it.
    func fadeOut(after delay: Double, over duration: Double, then done: @escaping () -> Void) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(Int(delay * 1000)))
            guard let self else { return }
            CATransaction.begin()
            CATransaction.setAnimationDuration(duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeIn))
            self.rig.root.opacity = 0
            CATransaction.commit()
            try? await Task.sleep(for: .milliseconds(Int(duration * 1000) + 30))
            self.panel.orderOut(nil)
            self.rig.root.opacity = 1
            done()
        }
    }

    /// Takes the overlay off screen. Called a moment after the resting wings have appeared, so
    /// there is never a frame without wings.
    func hide() {
        panel.orderOut(nil)
    }

    @objc private func tick(_ link: CADisplayLink) {
        guard self.link === link, var plan else { return }
        if plan.direction == .down {
            // The overlay has had a refresh to present the exact resting pose. Hand
            // over the stationary pair before starting the first moving frame.
            let depart = onDeparture, finish = onFinish
            cancel()
            depart?()
            rig.flyHome(plan, origin: origin) { finish?(plan.dock) }
            return
        }
        let now = max(link.targetTimestamp, CACurrentMediaTime())
        let time = max(0, now - startTime)
        if let change = retarget {
            plan.rest = change.pose(at: now)
            self.plan = plan
            if now >= change.end { retarget = nil }
        }
        rig.apply(plan.pose(at: time), origin: origin)
        if !arrived, time >= plan.arrival {
            arrived = true
            let arrival = onArrival
            onArrival = nil
            arrival?()
        }
        if time >= plan.total, retarget == nil {
            let finish = onFinish
            // Pass the exact rendered destination across the handoff. cancel()
            // discards the plan, including all live updates made after takeoff.
            let landed = plan.rest
            cancel()
            rig.apply(landed, origin: origin)
            finish?(landed)
        }
    }
}

/// The last frame is the destination exactly, independent of display refresh rate.
struct LandingMotion {
    let start: Double
    let from: WingPose
    let to: WingPose
    var end: Double { start + 0.14 }
    func pose(at time: Double) -> WingPose {
        if time <= start { return from }
        if time >= end { return to }
        let fraction = (time - start) / (end - start)
        return NotchLayout.glide(from: from, to: to, elapsed: fraction * NotchLayout.glideDuration)
    }
}
