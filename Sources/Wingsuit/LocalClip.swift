import AppKit
import AVFoundation
import Carbon.HIToolbox
import ScreenCaptureKit
import WingsuitKernel

/// A single approved region of the current window, recorded locally without audio.
@MainActor enum LocalClip {
    nonisolated static let reviewInterrupted = "Not run: recording review interrupted. Recheck the updated request before recording."
    enum Problem: Error { case changed, incomplete }
    private static let fps = 10
    private static let seconds = 3

    struct Window: Equatable {
        let id: CGWindowID
        let bounds: CGRect

        /// Quartz and ScreenCaptureKit both use global top-left coordinates.
        static func front(of pid: pid_t) -> Self? {
            guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]], let item = list.first(where: {
                    $0[kCGWindowLayer as String] as? Int == 0 && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
                }), item[kCGWindowOwnerPID as String] as? pid_t == pid,
                let id = item[kCGWindowNumber as String] as? CGWindowID,
                let raw = item[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary) else { return nil }
            return Self(id: id, bounds: bounds)
        }
    }

    /// Round inward in display points, then scale the selected pixels to even H.264 dimensions.
    static func selection(_ region: CGRect, preview: CGSize, display: CGRect, window: CGRect) -> CGRect? {
        guard let rect = LocalScreenshot.mappedRegion(region, from: preview, to: display.size),
              rect.width >= 16, rect.height >= 16,
              window.contains(rect.offsetBy(dx: display.minX, dy: display.minY)) else { return nil }
        return rect
    }

    private static func inputCounts() -> [UInt32] {
        let events: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                     .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        return events.map { CGEventSource.counterForEventType(.hidSystemState, eventType: $0) }
    }

    static func save(on screen: NSScreen, executor: Executor, region: CGRect, sighting: Sighting,
                     destination: LocalScreenshot.Destination,
                     status: @MainActor (String) -> Void) async -> String {
        let display = screen.displayID, frame = screen.frame, scale = screen.backingScaleFactor
        let bounds = CGDisplayBounds(display), restricted = ScreenEyes.frontAppOnly
        let changed = "Not done: recording target changed or interrupted. Select the region again."
        guard LocalScreenshot.validRegion(region, in: sighting.pixelSize) else {
            return "Not done: choose a rectangle inside the latest screenshot."
        }
        guard !executor.dryRun else { return "Practice: would record a three-second clip without sound." }
        guard let watch = try? await FrontAppCapture.begin(),
              let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier == watch.target.pid,
              let bundle = front.bundleIdentifier, !bundle.isEmpty,
              let window = Window.front(of: watch.target.pid),
              let rect = selection(region, preview: sighting.pixelSize, display: bounds, window: window.bounds)
        else { return "Not done: choose an area entirely inside the front window." }
        let pid = watch.target.pid
        var baseline: [UInt32]?
        @MainActor func validate() throws {
            if let baseline, inputCounts() != baseline { throw Problem.changed }
            try Task.checkCancellation()
            try watch.verify()
            guard !executor.redirected(), !executor.dryRun, executor.controlMode().controlsMac,
                  !IsSecureEventInputEnabled(), !Executor.isOwnersAlone(bundle),
                  ScreenEyes.frontAppOnly == restricted, ScreenEyes.isAllowed,
                  LocalScreenshot.matches(sighting, display: display, frame: frame, restricted: restricted, front: pid),
                  !(executor.ownerActiveAt().map { $0 > sighting.capturedAt } ?? false),
                  let active = NSScreen.screens.first(where: { $0.displayID == display }),
                  active.frame == frame, active.backingScaleFactor == scale, CGDisplayBounds(display) == bounds,
                  Window.front(of: pid) == window else { throw Problem.changed }
        }
        do {
            try validate()
            let area = "\(Int(region.width))×\(Int(region.height)) at (\(Int(region.minX)), \(Int(region.minY)))"
            let question = "Record \(area) in \(front.localizedName ?? bundle) for 3 seconds without audio? Save to \(destination.label)."
            switch await executor.approve(Approval(question: question, verb: "Record")) {
            case .approved: break
            case .declined: return "Not done: recording declined."
            case .withdrawn: return reviewInterrupted
            }
            try validate()
            // Begin counting hardware events only after the owner's approval click.
            baseline = inputCounts()
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard let target = content.windows.first(where: { $0.windowID == window.id }),
                  target.owningApplication?.processID == pid, target.frame == window.bounds,
                  let monitor = content.displays.first(where: { $0.displayID == display }), monitor.frame == bounds
            else { return changed }
            // Include only the approved window. No desktop, Wingsuit views, menus or child windows.
            let filter = SCContentFilter(display: monitor, including: [target])
            filter.includeMenuBar = false
            guard filter.includedWindows.map(\.windowID) == [window.id] else { return changed }
            let config = SCStreamConfiguration()
            config.sourceRect = rect
            config.width = max(16, Int(region.width) / 2 * 2)
            config.height = max(16, Int(region.height) / 2 * 2)
            config.showsCursor = false
            config.includeChildWindows = false
            config.capturesAudio = false
            config.captureMicrophone = false
            let saved = try await record(in: destination.folder, width: config.width, height: config.height,
                                         selection: destination.selection, validate: validate, status: status) {
                try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            }
            return LocalScreenshot.receipt(for: saved, destination: destination)
        } catch is Problem, is CancellationError, is ScreenEyes.Problem {
            return changed
        } catch {
            return "Not done: could not save the recording. Check Screen Recording and \(destination.receiptLabel) access."
        }
    }

    static func frame(width: Int, height: Int, deadline: ContinuousClock.Instant,
                      validate: @MainActor () throws -> Void,
                      capture: @MainActor () async throws -> CGImage) async throws -> CGImage {
        guard ContinuousClock.now < deadline else { throw Problem.incomplete }
        let image = try await ScreenEyes.checkedFrame(validate: validate, capture: capture)
        guard image.width == width, image.height == height, ContinuousClock.now < deadline else { throw Problem.changed }
        return image
    }

    /// Capture against a monotonic clock. A delayed frame never extends the approved interval.
    static func record(in folder: URL, id: UUID = UUID(), width: Int, height: Int,
                       selection: LocalScreenshot.ChosenFolder? = nil,
                       validate: @MainActor () throws -> Void, status: @MainActor (String) -> Void,
                       capture: @MainActor () async throws -> CGImage) async throws -> URL {
        @MainActor func check() throws {
            try Task.checkCancellation()
            try validate()
        }
        try check()
        let fm = FileManager.default
        guard selection == nil || selection?.url == folder else { throw CocoaError(.fileWriteNoPermission) }
        let directory = try selection?.openDirectory()
        defer { if let directory { close(directory) } }
        let saved = folder.appendingPathComponent("Wingsuit-\(id.uuidString).mp4")
        guard !fm.fileExists(atPath: saved.path) else { throw CocoaError(.fileWriteFileExists) }
        if selection == nil {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard try folder.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw Problem.incomplete }
        let staging = folder.appendingPathComponent(".clip-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("video.mp4")
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mp4)
        let options: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: options)
        guard writer.canAdd(input) else { throw Problem.incomplete }
        let attributes = CVPixelBufferCreationAttributes(pixelFormatType: .init(rawValue: kCVPixelFormatType_32BGRA),
                                                         size: .init(width: width, height: height), compatibility: .cgBitmapContext)
        let receiver = writer.inputPixelBufferReceiver(for: input, pixelBufferAttributes: attributes)
        try writer.start()
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.startSession(atSourceTime: .zero)
        let start = ContinuousClock.now
        for index in 0..<(fps * seconds) {
            try await Task.sleep(until: start + .milliseconds(1000 * index / fps), clock: .continuous)
            try check()
            if index % fps == 0 { status("Recording \(seconds - index / fps) s remaining") }
            let image = try await frame(width: width, height: height, deadline: start + .seconds(seconds),
                                        validate: check, capture: capture)
            let buffer = try await pixels(image, attributes: attributes)
            try check()
            try await receiver.append(buffer, with: CMTime(value: Int64(index), timescale: Int32(fps)))
        }
        try await Task.sleep(until: start + .seconds(seconds), clock: .continuous)
        try check()
        status("Recording complete. Saving")
        let end = CMTime(value: Int64(seconds), timescale: 1)
        writer.endSession(atSourceTime: end)
        receiver.finish()
        await writer.finishWriting()
        try check()
        guard writer.status == .completed else { throw Problem.incomplete }
        let asset = AVURLAsset(url: temporary)
        let tracks = try await asset.load(.tracks)
        guard tracks.count == 1, tracks[0].mediaType == .video, try await asset.load(.duration) == end,
              try await tracks[0].load(.naturalSize) == CGSize(width: width, height: height),
              chmod(temporary.path, 0o600) == 0 else { throw Problem.incomplete }
        try check()
        // Atomic, exclusive publication on the same volume. Never replace a pre-existing file.
        if let directory, let selection {
            let current = try selection.openDirectory()
            defer { close(current) }
            guard linkat(directory, staging.lastPathComponent + "/video.mp4", directory, saved.lastPathComponent, 0) == 0
            else { throw CocoaError(.fileWriteUnknown) }
            do { try check() } catch { _ = unlinkat(directory, saved.lastPathComponent, 0); throw error }
        } else {
            guard link(temporary.path, saved.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            do { try check() } catch { try? fm.removeItem(at: saved); throw error }
        }
        return saved
    }

    @concurrent private static func pixels(_ image: CGImage, attributes: CVPixelBufferCreationAttributes) async throws -> CVReadOnlyPixelBuffer {
        var pixel = try CVMutablePixelBuffer(attributes)
        try pixel.accessUnsafeMutableRawPlaneBytes { planes in
            guard let plane = planes.first, let base = plane.bytes.baseAddress,
                  let context = CGContext(data: base, width: image.width, height: image.height, bitsPerComponent: 8,
                                          bytesPerRow: plane.properties.bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
            else { throw Problem.incomplete }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return CVReadOnlyPixelBuffer(pixel)
    }
}
