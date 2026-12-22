import CoreGraphics
import Foundation

/// Where the two wings are and how they are held. Coordinates are AppKit's global ones:
/// origin at the bottom left of the main screen, y up.
struct WingPose: Equatable {
    /// The midpoint between the two roots.
    var center: CGPoint
    /// The height of one wing on screen.
    var wingHeight: CGFloat
    /// The distance between the two roots. The cutout sits in this gap.
    var rootGap: CGFloat
    /// How far the tips are raised from the drawn position, in radians. Negative lowers them.
    var lift: CGFloat
    var opacity: CGFloat = 1
    /// How far the wings are rocked against each other: the left raised by this and the right
    /// lowered by it. Zero everywhere except in the thinking mood (`WingMood`).
    var tilt: CGFloat = 0
}

enum FlightDirection {
    /// From the Dock icon up to the resting place.
    case up
    /// From the resting place back into the Dock icon.
    case down
}

/// One flight, as a pure function of time, so the same motion drives the screen and the
/// frame-by-frame check in FlightStrip.
struct FlightPlan {
    /// The wings exactly as the Dock icon draws them (`WingArt.dockPose`).
    var dock: WingPose
    var rest: WingPose
    var naturalGapRatio: CGFloat
    var direction: FlightDirection

    var duration: Double { Tuning.flightDuration }

    /// Rising ends with a short settle as the wings fold into place.
    var total: Double { direction == .up ? duration + Tuning.settleDuration : duration }

    /// A little before the wings land: the composer opens now, so it is already opening as they
    /// part around it.
    var arrival: Double { duration * 0.7 }

    func pose(at time: Double) -> WingPose {
        if direction == .down {
            if time <= 0 { return rest }
            if time >= duration { return dock }
        }
        let u = CGFloat(min(max(time / duration, 0), 1))
        let eased: CGFloat
        switch direction {
        case .up:
            // A brief run-up off the icon, so the first frame does not jump, then the fast climb
            // that slows into the bar.
            let a = Tuning.launchRunUp
            let w = (u < a ? u * u / (2 * a) : u - a / 2) / (1 - a / 2)
            eased = 1 - pow(1 - w, Tuning.arrivalEase)
        case .down:
            // Continuous acceleration through the middle, with no speed spike at halfway.
            eased = (1 - cos(.pi * u)) / 2
        }
        /// 0 at the Dock, 1 at the resting place.
        let p = direction == .up ? eased : 1 - eased

        // The path: up from the icon, bending towards the resting place.
        let delta = CGPoint(x: rest.center.x - dock.center.x, y: rest.center.y - dock.center.y)
        let bulge = min(140, abs(delta.y) * 0.14) * (delta.x >= 0 ? -1 : 1)
        let control = CGPoint(x: dock.center.x + delta.x * 0.12 + bulge, y: dock.center.y + delta.y * 0.62)
        var center = bezier(dock.center, control, rest.center, p)

        // Size: icon size at the Dock, resting size at the top, larger in between.
        let swell = 1 + Tuning.flightSwell * sin(.pi * p)
        let height = lerp(dock.wingHeight, rest.wingHeight, smoothstep(0, 1, p)) * swell

        // The wings fly as a pair. In the last stretch at either end each one moves to its own
        // place: the two ends of the bar, or the two wings drawn in the icon.
        let nearRest: CGFloat, nearDock: CGFloat
        switch direction {
        case .up:
            let toRest = hypot(rest.center.x - center.x, rest.center.y - center.y)
            let toDock = hypot(dock.center.x - center.x, dock.center.y - center.y)
            nearRest = 1 - smoothstep(8, Tuning.partingDistance, toRest)
            nearDock = 1 - smoothstep(2, Tuning.dockingDistance, toDock)
        case .down:
            // A distance threshold could collapse a wide bar in just two frames on a
            // long flight, or leave it spread over the icon on a very short one.
            nearRest = 1 - smoothstep(0, Tuning.returnFold, u)
            nearDock = smoothstep(Tuning.returnDocking, 1, u)
        }
        let paired = lerp(naturalGapRatio * height, dock.rootGap, nearDock)
        let gap = lerp(paired, rest.rootGap, nearRest)

        // The wingbeat. Rising starts from the drawn position and arrives with the wings raised,
        // so the settle can fold them down. Returning ends exactly as drawn in the icon.
        let beats = direction == .up ? Tuning.wingbeats : floor(Tuning.wingbeats)
        let phase = 2 * .pi * CGFloat(beats) * u
        let strength: CGFloat
        switch direction {
        case .up: strength = lerp(Tuning.launchBeat, Tuning.landingBeat, pow(u, 0.8))
        case .down:
            strength = Tuning.launchBeat * (1 - u)
                * smoothstep(Tuning.returnBeatStart, Tuning.returnBeatFull, u)
        }
        let held = direction == .up ? smoothstep(0.82, 1, p) : nearRest
        var lift = strength * sin(phase) + rest.lift * held
        // The rock of a mood (`WingMood.thinking`) the wings leave with, eased out as they go.
        let tilt = rest.tilt * held
        let bob = 0.05 * height * (1 - cos(phase)) * (1 - u)
        center.y += direction == .up ? bob : bob * (1 - nearRest)

        if direction == .up, time > duration {
            let t = CGFloat(min((time - duration) / Tuning.settleDuration, 1))
            lift = rest.lift + Tuning.landingBeat * exp(-5.5 * t) * cos(9 * t)
        }

        return WingPose(center: center, wingHeight: height, rootGap: gap, lift: lift,
                        opacity: lerp(dock.opacity, rest.opacity, nearRest), tilt: tilt)
    }
}

// MARK: - Small maths

func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat { a + (b - a) * t }

func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
    let t = min(max((x - edge0) / (edge1 - edge0), 0), 1)
    return t * t * (3 - 2 * t)
}

func easeOut(_ t: CGFloat) -> CGFloat { 1 - pow(1 - t, 3) }

func easeInOut(_ t: CGFloat) -> CGFloat {
    t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2
}

func bezier(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
    let k = 1 - t
    return CGPoint(
        x: k * k * a.x + 2 * k * t * c.x + t * t * b.x,
        y: k * k * a.y + 2 * k * t * c.y + t * t * b.y
    )
}
