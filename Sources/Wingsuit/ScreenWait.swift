import AppKit
import Carbon.HIToolbox
import ScreenCaptureKit

/// Local observations only. The caller takes a fresh task picture after the
/// wait. Neither inactivity nor a different image establishes that a job finished.
enum ScreenWait {
    struct Request {
        let timeout: Duration
        let quiet: Duration?
        let area: CGRect?

        init?(_ args: ActionArguments) {
            guard let seconds = args.seconds, seconds.isFinite, seconds > 0, seconds <= 3600 else { return nil }
            timeout = .seconds(seconds)
            switch args.condition {
            case "change" where args.quiet_seconds == nil: quiet = nil
            case "quiet":
                let value = args.quiet_seconds ?? 1
                guard value.isFinite, value > 0, value < seconds else { return nil }
                quiet = .seconds(value)
            default: return nil
            }
            if [args.x, args.y, args.width, args.height].allSatisfy({ $0 == nil }) { area = nil }
            else {
                guard let rect = args.captureArea, LocalScreenshot.validRegion(rect, in: CGSize(width: rect.maxX, height: rect.maxY))
                else { return nil }
                area = rect
            }
        }

        /// Crop both the model's baseline and each local sample to the same
        /// pixels. Unspecified coordinates mean the visible front window.
        func region(preview: CGSize, display: CGRect, window: CGRect) -> CGRect? {
            let visible = window.intersection(display).offsetBy(dx: -display.minX, dy: -display.minY)
            guard !visible.isEmpty, display.width > 0, display.height > 0 else { return nil }
            let sx = preview.width / display.width, sy = preview.height / display.height
            let x = ceil(visible.minX * sx), y = ceil(visible.minY * sy)
            let bounds = CGRect(x: x, y: y, width: floor(visible.maxX * sx) - x, height: floor(visible.maxY * sy) - y)
            let selected = area ?? bounds
            guard bounds.size.width > 0, bounds.size.height > 0, bounds.contains(selected),
                  LocalScreenshot.validRegion(selected, in: preview) else { return nil }
            return selected
        }
    }

    enum Result: String {
        case changed = "Visible change detected. Check the fresh view before continuing."
        case quiet = "Observed quiet for the requested interval. Verify the job's status."
        case timeout = "Not done: timed out. Check the current view. Do not repeat automatically."
        case interrupted = "Interrupted by owner input. Reconcile the request against a fresh view."
        case unavailable = "Not done: the front window changed or could not be observed safely."
    }

    struct Timeline {
        let quiet: Duration?
        private var stableSince: ContinuousClock.Instant?
        private var last: ContinuousClock.Instant?

        init(quiet: Duration?) { self.quiet = quiet }

        mutating func sample(changed: Bool, at time: ContinuousClock.Instant) -> Result? {
            guard let quiet else { return changed ? .changed : nil }
            // Sleep and missing observations are never evidence of quiet.
            if changed || last == nil || last.map({ time - $0 > .seconds(1) }) == true { stableSince = time }
            last = time
            guard let stableSince, time - stableSince >= quiet else { return nil }
            return .quiet
        }
    }

    @MainActor static func run(_ arguments: ActionArguments, on screen: NSScreen, seen: Sighting, executor: Executor,
                               interrupted: @escaping @MainActor () -> Bool,
                               status: @MainActor (String) -> Void) async -> String {
        guard let request = Request(arguments) else { return "Not done: invalid condition, time limit or region." }
        guard !executor.dryRun else { return "Practice: would watch locally until the condition or time limit." }
        let deadline = ContinuousClock.now + request.timeout
        let result = await bounded(until: deadline, interrupted: {
            interrupted() || executor.redirected() || (executor.ownerActiveAt().map { $0 > seen.capturedAt } ?? false)
        }, status: status) {
            try await observe(request, on: screen, seen: seen, executor: executor, deadline: deadline)
        }
        return result.rawValue
    }

    /// The capture API can suspend past cancellation. Bound the entire operation
    /// including setup and discard any late result. Only one capture is in flight.
    @MainActor static func bounded(until deadline: ContinuousClock.Instant, interrupted: () -> Bool,
                                   status: (String) -> Void,
                                   observe: @escaping @MainActor () async throws -> Result) async -> Result {
        var outcome: Result?
        let worker = Task { @MainActor in
            guard !Task.isCancelled else { return }
            do { outcome = try await observe() }
            catch { outcome = .unavailable }
        }
        defer { worker.cancel() }
        var displayed = 0
        while !Task.isCancelled && !interrupted() {
            let now = ContinuousClock.now
            guard now < deadline else { return .timeout }
            if let outcome { return outcome }
            let remaining = Int((deadline - now).components.seconds) + 1
            if remaining != displayed {
                displayed = remaining
                status("Watching locally · \(remaining) s left")
            }
            do { try await Task.sleep(until: min(deadline, now + .milliseconds(50)), clock: .continuous) }
            catch { return .interrupted }
        }
        return .interrupted
    }

    @MainActor private static func observe(_ request: Request, on screen: NSScreen, seen: Sighting,
                                          executor: Executor, deadline: ContinuousClock.Instant) async throws -> Result {
        let display = screen.displayID, bounds = CGDisplayBounds(display), scale = screen.backingScaleFactor
        let restricted = ScreenEyes.frontAppOnly
        let focus = try await FrontAppCapture.begin()
        let pid = focus.target.pid
        guard let bundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, !bundle.isEmpty,
              !Executor.isOwnersAlone(bundle), let window = LocalClip.Window.front(of: pid),
              let area = request.region(preview: seen.pixelSize, display: bounds, window: window.bounds),
              let baseline = seen.image.cropping(to: area) else { return .unavailable }

        @MainActor func validate() throws {
            try Task.checkCancellation()
            try focus.verify()
            guard ContinuousClock.now < deadline, !executor.dryRun, executor.controlMode().controlsMac,
                  !executor.redirected(), !IsSecureEventInputEnabled(), ScreenEyes.isAllowed,
                  ScreenEyes.frontAppOnly == restricted, CGDisplayBounds(display) == bounds,
                  let current = NSScreen.screens.first(where: { $0.displayID == display }),
                  current.backingScaleFactor == scale, LocalClip.Window.front(of: pid) == window,
                  LocalScreenshot.matches(seen, display: display, frame: current.frame, restricted: restricted, front: pid)
            else { throw ScreenEyes.Problem.noPicture }
        }
        try validate()
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard let monitor = content.displays.first(where: { $0.displayID == display }), monitor.frame == bounds,
              let target = content.windows.first(where: { $0.windowID == window.id }),
              target.owningApplication?.processID == pid, target.frame == window.bounds else { return .unavailable }
        // Even when broader screenshots are enabled, include only the pinned window.
        let filter = SCContentFilter(display: monitor, including: [target])
        filter.includeMenuBar = false
        guard filter.includedWindows.map(\.windowID) == [window.id] else { return .unavailable }
        let config = SCStreamConfiguration()
        config.sourceRect = area.applying(CGAffineTransform(scaleX: bounds.width / seen.pixelSize.width,
                                                            y: bounds.height / seen.pixelSize.height))
        config.width = baseline.width
        config.height = baseline.height
        config.showsCursor = false
        config.includeChildWindows = false
        config.capturesAudio = false
        config.captureMicrophone = false
        @MainActor func capture() async throws -> CGImage {
            try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
        var previous = baseline
        var timeline = Timeline(quiet: request.quiet)
        let interval = request.quiet.map { max(.milliseconds(50), min(.milliseconds(300), $0 / 3)) } ?? .milliseconds(500)
        while true {
            let frame = try await ScreenEyes.checkedFrame(validate: validate, capture: capture)
            guard frame.width == baseline.width, frame.height == baseline.height else { return .unavailable }
            let changed = await differs(previous, frame)
            try validate()
            if let result = timeline.sample(changed: changed, at: .now) { return result }
            if changed { previous = frame }
            try await Task.sleep(for: interval)
        }
    }

    @concurrent static func differs(_ a: CGImage, _ b: CGImage) async -> Bool {
        // Bound work on unusually tall/narrow regions too.
        let width = max(1, min(a.width, 384 * a.width / max(a.width, a.height)))
        let threshold = min(6, width * max(1, width * a.height / a.width) / 1024)
        return Executor.changedPixels(a, b, width: width) > threshold
    }
}
