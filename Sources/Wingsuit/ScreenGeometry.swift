import AppKit

/// The top of one screen, in AppKit's global coordinates (origin bottom left, y up).
struct TopGeometry {
    var frame: CGRect
    /// Keep the whole composer and its decision card clear of the Dock.
    /// Synthetic displays have no reserved area unless a test supplies it.
    var visibleFrame: CGRect?
    var workArea: CGRect {
        guard let visibleFrame, !visibleFrame.isEmpty else { return frame }
        let area = frame.intersection(visibleFrame)
        return area.isEmpty ? frame : area
    }
    var menuBarHeight: CGFloat
    /// The band at the top that macOS reports as hidden by the camera cutout, if there is one.
    var cutoutBand: CGRect?

    /// A sample notched MacBook Pro screen, for the style previews and the frame-by-frame checks.
    static let sampleNotchedScreen = TopGeometry(
        frame: CGRect(x: 0, y: 0, width: 1736, height: 1133),
        menuBarHeight: 40,
        cutoutBand: CGRect(x: 838.5, y: 1093, width: 59, height: 40)
    )

    init(frame: CGRect, menuBarHeight: CGFloat, cutoutBand: CGRect?) {
        self.frame = frame
        self.menuBarHeight = menuBarHeight
        self.cutoutBand = cutoutBand
    }

    @MainActor
    init(screen: NSScreen) {
        frame = screen.frame
        visibleFrame = screen.visibleFrame
        let top = screen.safeAreaInsets.top
        menuBarHeight = max(top, NSStatusBar.system.thickness, frame.maxY - screen.visibleFrame.maxY)
        if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea,
           left.width > 0, right.width > 0, right.minX > left.maxX, top > 0 {
            cutoutBand = CGRect(x: left.maxX, y: frame.maxY - top, width: right.minX - left.maxX, height: top)
        } else {
            cutoutBand = nil
        }
    }

    /// The panel, including the wings' headroom, stays below the menu bar and camera band.
    /// Only the separate notch perch uses the camera band itself.
    var composerTop: CGFloat {
        var limit = frame.maxY - menuBarHeight
        if let band = cutoutBand {
            let indicatorBottom = frame.maxY - Tuning.pillCenterFromTop - Tuning.voidHeight / 2
            limit = min(limit, band.minY, indicatorBottom)
        }
        return floor(limit) - 2
    }

    /// Our estimate of the camera cutout itself, inside the band.
    var pill: CGRect? {
        guard let band = cutoutBand else { return nil }
        return CGRect(
            x: band.minX,
            y: frame.maxY - Tuning.pillCenterFromTop - Tuning.pillHeight / 2,
            width: band.width,
            height: Tuning.pillHeight
        )
    }

    /// Where the wings come to rest on this screen: one wing on each side of the camera cutout,
    /// or floating below the menu bar on a screen without one.
    func restPose(art: WingArt) -> WingPose {
        guard let band = cutoutBand else {
            let height = Tuning.floatingWingHeight
            return WingPose(
                center: CGPoint(x: frame.midX, y: frame.maxY - menuBarHeight - Tuning.floatingDrop),
                wingHeight: height,
                rootGap: art.naturalGapRatio * height,
                lift: 0
            )
        }
        return WingPose(
            center: CGPoint(x: band.midX, y: frame.maxY - Tuning.pillCenterFromTop),
            wingHeight: Tuning.restWingHeight,
            rootGap: band.width - 2 * Tuning.rootOverlap,
            lift: Tuning.restLift
        )
    }
}
