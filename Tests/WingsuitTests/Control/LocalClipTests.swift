import AVFoundation
import Testing
@testable import Wingsuit

extension AllChecks.ControlChecks {
    @Test func clipMustFitTheFrontWindowOnTheSelectedDisplay() {
        let display = CGRect(x: -1500, y: 200, width: 1500, height: 900)
        let window = CGRect(x: -1200, y: 290, width: 750, height: 450)
        let preview = CGSize(width: 1000, height: 600)
        let area = CGRect(x: 201, y: 61, width: 499, height: 299)
        let selected = LocalClip.selection(area, preview: preview, display: display, window: window)
        #expect(selected == CGRect(x: 302, y: 92, width: 748, height: 448))
        for invalid in [area.offsetBy(dx: 2, dy: 0), area.offsetBy(dx: 0, dy: -3), area.offsetBy(dx: -700, dy: 0),
                        CGRect(x: 300, y: 200, width: 1, height: 15), .infinite, .zero] {
            #expect(LocalClip.selection(invalid, preview: preview, display: display, window: window) == nil)
        }
        let target = LocalClip.Window(id: 2, bounds: window)
        #expect(target != LocalClip.Window(id: 3, bounds: window))
        #expect(target != LocalClip.Window(id: 2, bounds: window.offsetBy(dx: 1, dy: 0)))
    }

    @Test func clipRejectsExpiredOrChangedFrames() async throws {
        let image = try ControlSelfTest.grey().image
        var valid = true
        var captures = 0
        let check: @MainActor () throws -> Void = { if !valid { throw LocalClip.Problem.changed } }
        let capture: @MainActor () async throws -> CGImage = {
            captures += 1
            valid = false
            return image
        }
        for deadline in [ContinuousClock.now - .seconds(1), .now + .seconds(2)] {
            do {
                _ = try await LocalClip.frame(width: image.width, height: image.height, deadline: deadline,
                                              validate: check, capture: capture)
                Issue.record("Returned a frame after the recording expired or the target changed.")
            } catch is LocalClip.Problem { }
        }
        #expect(captures == 1)
        do {
            _ = try await LocalClip.frame(width: image.width + 2, height: image.height, deadline: .now + .seconds(2),
                                          validate: {}, capture: { image })
            Issue.record("Accepted a frame with the wrong dimensions.")
        } catch is LocalClip.Problem { }
    }

    @Test func cancelledAndDuplicateClipsCannotWrite() async throws {
        let folder = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let id = UUID()
        let path = folder.appendingPathComponent("Wingsuit-\(id.uuidString).mp4")
        let fm = FileManager.default
        defer { try? fm.removeItem(at: folder) }
        @MainActor func attempt() async throws -> URL {
            try await LocalClip.record(in: folder, id: id, width: 192, height: 128, validate: {}, status: { _ in }) {
                Issue.record("Capture should not have started.")
                throw LocalClip.Problem.changed
            }
        }
        let task = Task { @MainActor in try await attempt() }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("A cancelled capture succeeded.")
        } catch is CancellationError { }
        #expect(!fm.fileExists(atPath: folder.path))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let original = Data("prior file".utf8)
        try original.write(to: path)
        do {
            _ = try await attempt()
            Issue.record("Replaced an existing movie.")
        } catch let error as CocoaError {
            #expect(error.code == .fileWriteFileExists)
        }
        #expect(try Data(contentsOf: path) == original)
        #expect(try fm.contentsOfDirectory(atPath: folder.path) == [path.lastPathComponent])
    }

}
