import AppKit
import CoreMedia
@preconcurrency import ScreenCaptureKit

/// Only timing information crosses the stream queue. A fresh observation still follows each
/// action. A quiet stream before the action, or a stopped stream, supplies no evidence.
struct ScreenActivity: Sendable {
    private var lastChange: ContinuousClock.Instant?
    private var lastFrame: ContinuousClock.Instant?

    mutating func record(changed: Bool, at time: ContinuousClock.Instant) {
        if changed { lastChange = time }
        lastFrame = time
    }

    enum Decision { case wait, settled, fallback }

    func decision(since start: ContinuousClock.Instant, now: ContinuousClock.Instant) -> Decision {
        guard now < start + .milliseconds(160) else { return .fallback }
        guard let lastChange, let lastFrame, lastFrame >= start else {
            return now < start + .milliseconds(50) ? .wait : .fallback
        }
        // Two quiet intervals at 30 Hz. A static screen may send no further buffers.
        return now >= max(start, lastChange) + .milliseconds(67) ? .settled : .wait
    }
}

/// The serial sample queue owns the timeline. Its newest value is sufficient even when
/// several changes arrive together. No image buffer is read, retained or forwarded.
private final class ChangeFrames: NSObject, SCStreamOutput, SCStreamDelegate {
    private var timeline = ScreenActivity()
    let readings = AsyncStream<ScreenActivity>.makeStream(bufferingPolicy: .bufferingNewest(1))

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        readings.continuation.finish()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sample.isValid,
              let info = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = info.first?[.status] as? Int else {
            readings.continuation.finish()
            return
        }
        if status == SCFrameStatus.started.rawValue { return }
        guard status == SCFrameStatus.complete.rawValue || status == SCFrameStatus.idle.rawValue else {
            readings.continuation.finish()
            return
        }
        timeline.record(changed: status == SCFrameStatus.complete.rawValue, at: .now)
        readings.continuation.yield(timeline)
    }
}

/// Optional for local tasks only. A full-display stream never runs in front-app-only mode.
/// Loss of any precondition returns the task to its regular per-action settling check.
@MainActor
final class ScreenChanges {
    nonisolated static let enabledKey = "watchScreenChanges"
    nonisolated static func enabled(in defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: enabledKey) && !ScreenEyes.restrictScreenshots(in: defaults)
    }

    private var monitor: Task<Void, Never>?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var latest: ScreenActivity?

    func start(screen: NSScreen) {
        stop()
        guard !Task.isCancelled, Self.enabled(), ScreenEyes.isAllowed else { return }
        let displayID = screen.displayID
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.sessionDidResignActiveNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            observe(name, center: workspace)
        }
        observe(NSApplication.didChangeScreenParametersNotification)
        observe(NSApplication.willTerminateNotification)
        observe(UserDefaults.didChangeNotification)

        monitor = Task { [weak self] in
            defer { if !Task.isCancelled { self?.stop() } }
            do {
                guard !Task.isCancelled, Self.enabled() else { return }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard !Task.isCancelled, Self.enabled(), ScreenEyes.isAllowed,
                      let display = content.displays.first(where: { $0.displayID == displayID }) else { return }
                let ours = content.applications.filter { $0.processID == getpid() }
                guard !ours.isEmpty else { return }
                let filter = SCContentFilter(display: display, excludingApplications: ours, exceptingWindows: [])
                let config = SCStreamConfiguration()
                config.width = 256
                config.height = max(2, 256 * display.height / max(1, display.width))
                config.showsCursor = false
                config.capturesAudio = false
                config.queueDepth = 3
                config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                let frames = ChangeFrames()
                let stream = SCStream(filter: filter, configuration: config, delegate: frames)
                try stream.addStreamOutput(frames, type: .screen,
                                           sampleHandlerQueue: DispatchQueue(label: "Wingsuit.screenChanges", qos: .userInitiated))
                try await stream.startCapture()
                for await reading in frames.readings.stream {
                    guard !Task.isCancelled, self != nil, Self.enabled() else { break }
                    self?.latest = reading
                }
                if !Task.isCancelled { self?.latest = nil }
                try? await stream.stopCapture()
            } catch { /* No timing hint. The regular observation path remains available. */ }
        }
    }

    private func observe(_ name: Notification.Name, center: NotificationCenter = .default) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if name != UserDefaults.didChangeNotification || !Self.enabled() { self?.stop() }
            }
        }
        observers.append((center, token))
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
        latest = nil
        for (center, token) in observers { center.removeObserver(token) }
        observers.removeAll()
    }

    func waitUntilSettled() async -> Bool {
        let start = ContinuousClock.now
        while let latest {
            guard !Task.isCancelled, Self.enabled() else { stop(); return false }
            switch latest.decision(since: start, now: .now) {
            case .settled:
                guard ScreenEyes.isAllowed else { stop(); return false }
                return true
            case .fallback: return false
            case .wait:
                do { try await Task.sleep(for: .milliseconds(8)) }
                catch { stop(); return false }
            }
        }
        if Task.isCancelled { stop() }
        return false
    }
}
