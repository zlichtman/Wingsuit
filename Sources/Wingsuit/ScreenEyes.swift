import AppKit
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import WingsuitKernel

/// Looking at the screen. macOS allows it only once the owner has switched Wingsuit on under
/// Screen & System Audio Recording, and full-display capture can include the ordinary Settings window.
enum ScreenEyes {
    enum Problem: Error { case noDisplay, noPicture, noFrontApplication }

    static let frontAppOnlyKey = "frontAppOnlyScreenshots"
    static var frontAppOnly: Bool { restrictScreenshots(in: .standard) }
    static func restrictScreenshots(in defaults: UserDefaults) -> Bool {
        defaults.bool(forKey: frontAppOnlyKey)
    }

    // SCStreamConfiguration keeps an unowned reference. Keep the color alive across every
    // asynchronous frame, including the small verification crops and settling sequence.
    private static let maskedBackground = CGColor(gray: 0, alpha: 1)

    /// The long edge of a picture for a cloud model, in pixels: the most Claude reads without
    /// shrinking it again. One value for every picture and every mapping into its pixels, so a
    /// point given in them always lands where the picture shows it.
    static let modelLongEdge: CGFloat = 1568

    static var isAllowed: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows macOS's own request the first time. After that macOS stays silent, so this opens
    /// the pane of System Settings where the switch is.
    @MainActor
    @discardableResult
    static func ask() -> String? {
        if !isAllowed, CGRequestScreenCaptureAccess() { return nil }
        return PrivacyPane.screen.open()
    }

    /// Model pictures and the small crops used to verify them share the same privacy setting.
    /// The rect always uses the display's own points, measured from its top left corner.
    static func picture(displayID: CGDirectDisplayID, rect: CGRect, pixelSize: CGSize) async throws -> CGImage {
        let capture = try await prepareCapture(displayID: displayID, rect: rect, pixelSize: pixelSize)
        return try await capture()
    }

    /// Reuse the display lookup only within a short sequence of settling frames. Every call
    /// captures new pixels. The next observation and the checks before acting start afresh.
    static func prepareCapture(displayID: CGDirectDisplayID, rect: CGRect, pixelSize: CGSize) async throws -> () async throws -> CGImage {
        try await prepare(displayID: displayID, rect: rect, pixelSize: pixelSize, layoutOnly: false).capture
    }

    /// Local Dock and notch measurements only. Their cropped pixels never go to a model.
    static func layoutPicture(displayID: CGDirectDisplayID, rect: CGRect, pixelSize: CGSize) async throws -> CGImage {
        let plan = try await prepare(displayID: displayID, rect: rect, pixelSize: pixelSize, layoutOnly: true)
        return try await plan.capture()
    }

    /// Only a local save may opt specific native notes into a capture. The
    /// front-app policy still applies and the notes-only path never falls
    /// back to the desktop, even if a note was closed during capture.
    @MainActor
    static func localPicture(on screen: NSScreen, noteIDs: [CGWindowID], notesOnly: Bool) async throws -> CGImage {
        let size = screen.frame.size
        let scale = screen.backingScaleFactor
        let prepared = try await prepare(
            displayID: screen.displayID, rect: CGRect(origin: .zero, size: size),
            pixelSize: CGSize(width: size.width * scale, height: size.height * scale),
            layoutOnly: false, noteIDs: Set(noteIDs), notesOnly: notesOnly)
        return try await prepared.capture()
    }

    private static func prepare(displayID: CGDirectDisplayID, rect: CGRect, pixelSize: CGSize,
                                layoutOnly: Bool, noteIDs: Set<CGWindowID> = [], notesOnly: Bool = false)
        async throws -> (capture: () async throws -> CGImage, frontPID: pid_t?) {
        try Task.checkCancellation()
        let restrict = !layoutOnly && frontAppOnly
        if restrict && notesOnly { throw Problem.noFrontApplication }
        let focus = restrict ? try await FrontAppCapture.begin() : nil
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw Problem.noDisplay }
        let filter: SCContentFilter
        let configuration = SCStreamConfiguration()
        let pid = ProcessInfo.processInfo.processIdentifier
        let notes = content.windows.filter { noteIDs.contains($0.windowID) && $0.owningApplication?.processID == pid }
        var crop = rect
        var pixels = pixelSize
        if notesOnly {
            guard !notes.isEmpty && notes.count == noteIDs.count else { throw Problem.noPicture }
            filter = SCContentFilter(display: display, including: notes)
            filter.includeMenuBar = false
            configuration.includeChildWindows = false
            let bounds = notes.reduce(CGRect.null) { $0.union($1.frame) }
            crop = bounds.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                .insetBy(dx: -12, dy: -12).intersection(rect)
            guard !crop.isEmpty else { throw Problem.noPicture }
            pixels = CGSize(width: crop.width * pixelSize.width / rect.width,
                            height: crop.height * pixelSize.height / rect.height)
        } else if let focus {
            let target = focus.target
            guard let app = content.applications.first(where: { $0.processID == target.pid }),
                  content.windows.contains(where: {
                      target.includes(owner: $0.owningApplication?.processID, onScreen: $0.isOnScreen,
                                      window: $0.frame, display: display.frame)
                  }) else { throw Problem.noFrontApplication }
            // An inclusion filter keeps the display coordinate system and removes the desktop,
            // Dock and other applications before any pixel reaches Wingsuit.
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
            filter.includeMenuBar = false
            configuration.includeChildWindows = false
            configuration.backgroundColor = maskedBackground
            try target.verifyFilter(processes: filter.includedApplications.map(\.processID))
        } else {
            let ours = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            // Wingsuit's ordinary windows (Settings) are shown like any app's; its bar, wings
            // and cursor float above every app and stay out of the picture.
            let ordinary = content.windows.filter { $0.owningApplication?.processID == pid && $0.windowLayer == 0 && $0.isOnScreen }
            filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: notes + ordinary)
        }
        configuration.sourceRect = crop
        configuration.width = max(1, Int(pixels.width.rounded()))
        configuration.height = max(1, Int(pixels.height.rounded()))
        configuration.showsCursor = false
        return ({
            try await checkedFrame(validate: {
                guard layoutOnly || restrict == frontAppOnly else { throw Problem.noPicture }
                try await focus?.verify()
            }, capture: {
                try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            })
        }, focus?.target.pid)
    }

    /// Return the filter's actual target with its pixels, independent of later setting changes.
    private static func observation(displayID: CGDirectDisplayID, rect: CGRect,
                                    pixelSize: CGSize) async throws -> (image: CGImage, frontPID: pid_t?) {
        let plan = try await prepare(displayID: displayID, rect: rect, pixelSize: pixelSize, layoutOnly: false)
        return (try await plan.capture(), plan.frontPID)
    }

    /// Discard a capture if the selected scope or front app changed while waiting for its pixels.
    static func checkedFrame<Image>(validate: () async throws -> Void, capture: () async throws -> Image) async throws -> Image {
        try Task.checkCancellation()
        try await validate()
        let image = try await capture()
        try Task.checkCancellation()
        try await validate()
        return image
    }

    /// The selected screen content as the model will see it, at most 1568 pixels on its long edge, as a
    /// picture and as a JPEG, with what is needed to map its pixels back to the screen.
    @MainActor
    static func observe(_ screen: NSScreen, longEdge: CGFloat = modelLongEdge, encodeImage: Bool = true) async throws -> Sighting {
        let frame = screen.frame
        let scale = min(1, longEdge / max(frame.width, frame.height))
        // The moment the picture is asked for: the frame is grabbed just after, so anything the
        // owner does from here on may be missing from it.
        let capturedAt = Moment.now
        let observed = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let (image, frontPID) = try await observation(
            displayID: screen.displayID, rect: CGRect(origin: .zero, size: frame.size),
            pixelSize: CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        )
        let data = encodeImage ? try encodeJPEG(image) : Data()
        return Sighting(displayID: screen.displayID, frame: frame, scale: CGFloat(image.width) / frame.width,
                        image: image, jpeg: data, capturedAt: capturedAt, capturedFrontPID: frontPID,
                        observedAppPID: observed == NSWorkspace.shared.frontmostApplication?.processIdentifier ? observed : nil)
    }

    /// Part of the screen at the display's own resolution, for detail the whole picture is too
    /// small to show. `area` is in the pixels of `seen`; it is cut to the screen.
    @MainActor
    static func closeUp(_ area: CGRect, of seen: Sighting) async throws -> CloseUp {
        guard let closer = CloseUp.plan(area, seen: seen, backing: NSScreen.screens.first { $0.displayID == seen.displayID }?.backingScaleFactor ?? 1)
        else { throw Problem.noPicture }
        let rect = CGRect(x: closer.area.minX / seen.scale, y: closer.area.minY / seen.scale,
                          width: closer.area.width / seen.scale, height: closer.area.height / seen.scale)
        let image = try await picture(displayID: seen.displayID, rect: rect, pixelSize: closer.size)
        return CloseUp(area: closer.area, size: closer.size, jpeg: try encodeJPEG(image))
    }

    struct CloseUp {
        /// What it shows, in the pixels of the picture it was asked from.
        let area: CGRect
        let size: CGSize
        let jpeg: Data

        /// The most it is enlarged past the display's own pixels: a small target is easier to
        /// read a little larger, and nothing is gained beyond that.
        private static let enlarged: CGFloat = 2

        static func plan(_ asked: CGRect, seen: Sighting, backing: CGFloat) -> (area: CGRect, size: CGSize)? {
            let area = asked.intersection(CGRect(origin: .zero, size: seen.pixelSize))
            guard area.width >= 8, area.height >= 8 else { return nil }
            let longest = max(seen.pixelSize.width, seen.pixelSize.height)
            let zoom = min(longest / max(area.width, area.height), backing * enlarged / seen.scale)
            return (area, CGSize(width: (area.width * zoom).rounded(), height: (area.height * zoom).rounded()))
        }

        /// What the model reads with it: how a spot in it maps to where a click there would go.
        var receipt: String {
            let zoom = String(format: "%.2f", size.width / area.width)
            return "Close-up of x \(Int(area.minX)) to \(Int(area.maxX)), y \(Int(area.minY)) to \(Int(area.maxY)), enlarged \(zoom) times. "
                + "Clicks still use the full screenshot's pixels: x = \(Int(area.minX)) + close-up x / \(zoom), y = \(Int(area.minY)) + close-up y / \(zoom)."
        }
    }

    /// A point in AppKit's global points as a pixel of `screenshotForModel`'s picture of the
    /// display with this frame, rounded; nil when it is off that display.
    static func modelPixel(_ point: CGPoint, displayFrame frame: CGRect) -> CGPoint? {
        guard frame.contains(point) else { return nil }
        let scale = min(1, modelLongEdge / max(frame.width, frame.height))
        return CGPoint(x: ((point.x - frame.minX) * scale).rounded(), y: ((frame.maxY - point.y) * scale).rounded())
    }

    /// The selected screen content as a JPEG small enough to send to a model, at most `modelLongEdge`
    /// pixels on its long edge.
    static func screenshotForModel(displayID: CGDirectDisplayID, displaySize: CGSize) async throws -> Data {
        let scale = min(1, modelLongEdge / max(displaySize.width, displaySize.height))
        let image = try await picture(
            displayID: displayID,
            rect: CGRect(origin: .zero, size: displaySize),
            pixelSize: CGSize(width: displaySize.width * scale, height: displaySize.height * scale)
        )
        return try encodeJPEG(image)
    }

    private static func encodeJPEG(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw Problem.noPicture
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw Problem.noPicture }
        return data as Data
    }
}

extension NSScreen {
    var displayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
    }
}
