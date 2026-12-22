import AppKit
import QuartzCore

enum WingSide: CaseIterable {
    case left, right
}

/// The two wings as layers, each hinged at its root. One rig draws a pose; the flight, the notch
/// and the frame-by-frame check all use it, so they cannot disagree.
@MainActor
final class WingRig {
    let root = CALayer()
    private let left = CALayer()
    private let right = CALayer()
    private let art: WingArt
    private(set) var pose: WingPose?

    init(art: WingArt, contentsScale: CGFloat) {
        self.art = art
        for (layer, wing) in [(left, art.left), (right, art.right)] {
            layer.contents = wing.image
            layer.contentsGravity = .resize
            layer.anchorPoint = wing.anchor
            layer.minificationFilter = .trilinear
            layer.magnificationFilter = .linear
            layer.contentsScale = contentsScale
            layer.allowsEdgeAntialiasing = true
            root.addSublayer(layer)
        }
    }

    /// Draws a pose at once, with no implicit animation.
    func apply(_ pose: WingPose, origin: CGPoint) {
        self.pose = pose
        let center = CGPoint(x: pose.center.x - origin.x, y: pose.center.y - origin.y)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        place(left, art.left, at: CGPoint(x: center.x - pose.rootGap / 2, y: center.y), pose: pose, angle: -(pose.lift + pose.tilt))
        place(right, art.right, at: CGPoint(x: center.x + pose.rootGap / 2, y: center.y), pose: pose, angle: pose.lift - pose.tilt)
        CATransaction.commit()
    }

    /// The return destination is fixed. Give both wings to the compositor in one
    /// transaction so a busy main run loop can't drop a beat or split the pair.
    func flyHome(_ plan: FlightPlan, origin: CGPoint, finished: @escaping @MainActor () -> Void) {
        precondition(plan.direction == .down)
        let count = max(1, Int(ceil(plan.duration * Tuning.returnSamplesPerSecond)))
        let poses = (0...count).map { plan.pose(at: plan.duration * Double($0) / Double(count)) }
        let leftMotion = Self.returnMotion(poses, side: .left, origin: origin, duration: plan.duration)
        let rightMotion = Self.returnMotion(poses, side: .right, origin: origin, duration: plan.duration)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock {
            Task { @MainActor in finished() }
        }
        // Both wings must start in the same layer-clock instant. A zero beginTime
        // waits for the next commit, briefly exposing the Dock pose on departure.
        let start = root.convertTime(CACurrentMediaTime(), from: nil)
        for animation in [leftMotion, rightMotion] {
            animation.beginTime = start
            animation.fillMode = .backwards
        }
        // Leave the model layers at the final pose when their animations are removed.
        apply(plan.dock, origin: origin)
        left.add(leftMotion, forKey: "flight")
        right.add(rightMotion, forKey: "flight")
        CATransaction.commit()
    }

    /// The image's hinge is the layer anchor. Animate scale about that hinge instead
    /// of resizing a window or redrawing a bitmap on each refresh.
    static func returnMotion(_ poses: [WingPose], side: WingSide, origin: CGPoint,
                             duration: Double) -> CAAnimationGroup {
        let sign: CGFloat = side == .left ? -1 : 1
        guard let finalHeight = poses.last?.wingHeight, finalHeight > 0 else {
            return CAAnimationGroup()
        }
        let position = CAKeyframeAnimation(keyPath: "position")
        position.values = poses.map { pose in
            NSValue(point: CGPoint(x: pose.center.x - origin.x + sign * pose.rootGap / 2,
                                   y: pose.center.y - origin.y))
        }
        let transform = CAKeyframeAnimation(keyPath: "transform")
        transform.values = poses.map { pose in
            let scale = pose.wingHeight / finalHeight
            let rotation = CATransform3DMakeRotation(sign * pose.lift - pose.tilt, 0, 0, 1)
            return NSValue(caTransform3D: CATransform3DScale(rotation, scale, scale, 1))
        }
        let opacity = CAKeyframeAnimation(keyPath: "opacity")
        opacity.values = poses.map { NSNumber(value: Double($0.opacity)) }
        let group = CAAnimationGroup()
        group.duration = duration
        group.timingFunction = CAMediaTimingFunction(name: .linear)
        for track in [position, transform, opacity] {
            track.duration = duration
            track.calculationMode = .linear
        }
        group.animations = [position, transform, opacity]
        return group
    }

    /// Draws only one of the two wings, for a window that holds just that one. Both are drawn
    /// unless this is called.
    func showOnly(_ side: WingSide) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        left.isHidden = side != .left
        right.isHidden = side != .right
        CATransaction.commit()
    }

    private func place(_ layer: CALayer, _ wing: WingImage, at point: CGPoint, pose: WingPose, angle: CGFloat) {
        layer.bounds = CGRect(x: 0, y: 0, width: pose.wingHeight * wing.aspect, height: pose.wingHeight)
        layer.position = point
        layer.setAffineTransform(CGAffineTransform(rotationAngle: angle))
        layer.opacity = Float(pose.opacity)
    }
}
