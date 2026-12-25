import AppKit
import ImageIO
import Testing
import WingsuitKernel
@testable import Wingsuit

extension AllChecks.ControlChecks {
    // Foundation shortens /private/var to its /var alias even after resolving the
    // URL. Pin the real temporary directory first so the intentional symlink
    // in the negative test is the only one in the path.
    private func screenshotScratch() throws -> URL {
        let base = try #require(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(base) }
        return URL(fileURLWithPath: String(cString: base)).appending(path: UUID().uuidString)
    }

    @Test func screenshotDestinationMatchesApprovalAndPrivateReceipt() async {
        let executor = Executor()
        var prompts = [Approval]()
        executor.approve = { prompts.append($0); return .approved }
        let name = "Wingsuit-id.png"
        let options: [(LocalScreenshot.Destination, URL, String)] = [
            (.pictures, URL.picturesDirectory.appending(path: "Wingsuit", directoryHint: .isDirectory), "Pictures/Wingsuit"),
            (.downloads, URL.downloadsDirectory, "Downloads"), (.desktop, URL.desktopDirectory, "Desktop")
        ]
        for (option, folder, label) in options {
            #expect(option.folder == folder)
            let issue = await LocalScreenshot.review(subject: "this display", destination: option, executor: executor)
            #expect(issue == nil)
            #expect(prompts.last == Approval(question: "Save this display to \(label)?", verb: "Save"))
            let receipt = LocalScreenshot.receipt(for: folder.appending(path: name), destination: option)
            #expect(receipt == "Verified: saved \(label)/\(name)")
        }
        #expect(prompts.count == 3)
        #expect(LocalScreenshot.Destination(rawValue: "../Desktop") == nil)
        #expect(LocalScreenshot.Destination(rawValue: "/tmp/file.png") == nil)
    }

    @Test func selectedCaptureFolderIsPrivateAndRequestsOverrideIt() async throws {
        let suite = "Wingsuit.CaptureFolder.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let root = try screenshotScratch()
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        typealias Destination = LocalScreenshot.Destination
        let chosen = try #require(LocalScreenshot.ChosenFolder(root))
        let key = LocalScreenshot.ChosenFolder.key
        #expect(Destination.resolve(nil, defaults: defaults) == .pictures)
        defaults.set(try JSONEncoder().encode(chosen), forKey: key)
        let target = try #require(Destination.resolve(nil, defaults: defaults))
        #expect(target == .chosen(chosen))
        #expect(target.label == chosen.displayPath)
        for (name, location) in Destination.named {
            #expect(Destination.resolve(name, defaults: defaults) == location)
        }
        #expect(Destination.resolve(root.path, defaults: defaults) == nil)
        #expect(Destination.resolve("chosen", defaults: defaults) == nil)
        defaults.set(Data([0]), forKey: key)
        #expect(Destination.resolve(nil, defaults: defaults) == nil)
        defaults.removeObject(forKey: key)
        #expect(Destination.resolve(nil, defaults: defaults) == .pictures)

        // Changing preferences after review cannot redirect the approved capture.
        let image = try ControlSelfTest.grey().image
        let file = try await LocalScreenshot.store(image, in: target.folder, selection: target.selection)
        #expect(file.deletingLastPathComponent().path == root.path)
        let receipt = LocalScreenshot.receipt(for: file, destination: target)
        #expect(Destination.recognizes(receipt) && !receipt.contains(root.lastPathComponent))
        var progress = TaskProgress("Keep this screenshot")
        progress.record([ToolResult(id: "s", name: "save_screenshot", text: receipt)], action: nil, changed: false)
        #expect(progress.checkpoint.contains(file.lastPathComponent))
    }

    @Test func screenshotConsentIsExplicitAndBoundToFolderScopeAndGrant() async throws {
        typealias Consent = LocalScreenshot.Consent
        let suite = "Wingsuit.ScreenshotConsent.\(UUID().uuidString)"
        let defaults = try #require(FixtureDefaults.suite(suite))
        defer { FixtureDefaults.remove(defaults, suite: suite) }
        let fm = FileManager.default
        let root = try screenshotScratch()
        let folder = root.appending(path: "Desktop")
        let other = root.appending(path: "Downloads")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        let selection = try #require(LocalScreenshot.ChosenFolder(folder))
        let key = LocalScreenshot.ChosenFolder.key
        let encoded = try JSONEncoder().encode(selection)
        defaults.set(encoded, forKey: key)
        defaults.set(false, forKey: ScreenEyes.frontAppOnlyKey)
        #expect(Consent.matching(folder, defaults: defaults) == nil)
        let grant = try #require(Consent(for: .chosen(selection), frontAppOnly: false))
        defaults.set(try JSONEncoder().encode(grant), forKey: Consent.key)
        // A named destination can differ in URL formatting from the picked folder.
        let named = URL(fileURLWithPath: folder.path, isDirectory: true)
        #expect(Consent.matching(named, defaults: defaults) == grant)
        #expect(Consent.matching(other, defaults: defaults) == nil)
        defaults.set(true, forKey: ScreenEyes.frontAppOnlyKey)
        #expect(Consent.matching(folder, defaults: defaults) == nil)
        defaults.set(false, forKey: ScreenEyes.frontAppOnlyKey)
        defaults.removeObject(forKey: key)
        #expect(Consent.matching(folder, defaults: defaults) == nil)
        defaults.set(encoded, forKey: key)
        defaults.removeObject(forKey: Consent.key)
        #expect(Consent.matching(folder, defaults: defaults) == nil)
        let renewed = try #require(Consent(for: .chosen(selection), frontAppOnly: false))
        #expect(renewed != grant)
        defaults.set(try JSONEncoder().encode(renewed), forKey: Consent.key)
        #expect(Consent.matching(folder, defaults: defaults) == renewed)
        let image = try ControlSelfTest.grey().image
        do {
            _ = try await LocalScreenshot.store(image, in: folder, consent: grant)
            Issue.record("An expired approval authorized a file write")
        } catch is LocalScreenshot.ConsentChanged {}
        #expect(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
        try fm.moveItem(at: folder, to: root.appending(path: "old"))
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        #expect(Consent.matching(folder, defaults: defaults) == nil)
        #expect(Consent(for: .chosen(selection), frontAppOnly: false) == nil)
    }

    @Test func selectedCaptureFolderCannotBeReplacedOrRedirected() async throws {
        let fm = FileManager.default
        let root = try screenshotScratch()
        let folder = root.appending(path: "selected")
        let moved = root.appending(path: "moved")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let selection = try #require(LocalScreenshot.ChosenFolder(folder))
        try fm.moveItem(at: folder, to: moved)
        try fm.createSymbolicLink(at: folder, withDestinationURL: moved)
        #expect(LocalScreenshot.ChosenFolder(folder) == nil)
        try fm.removeItem(at: folder)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let image = try ControlSelfTest.grey().image
        do {
            _ = try await LocalScreenshot.store(image, in: folder, selection: selection)
            Issue.record("Screenshot accepted a different directory at the old path")
        } catch is CocoaError {}
        do {
            _ = try await LocalClip.record(in: folder, width: 192, height: 128, selection: selection,
                                           validate: {}, status: { _ in }) {
                Issue.record("Recording started in a replaced folder")
                throw LocalClip.Problem.changed
            }
            Issue.record("Recording accepted a different directory at the old path")
        } catch is CocoaError {}
        #expect(try fm.contentsOfDirectory(atPath: folder.path).isEmpty)
    }

    @Test func redirectedScreenshotReviewRequiresFreshApproval() async {
        let executor = Executor()
        var count = 0
        executor.approve = { _ in count += 1; return count == 1 ? .withdrawn : .declined }
        let first = await LocalScreenshot.review(subject: "the front app", destination: .pictures, executor: executor)
        #expect(first == LocalScreenshot.reviewInterrupted)
        // A real decline remains final even when an owner update also arrived.
        executor.redirected = { true }
        let second = await LocalScreenshot.review(subject: "the front app", destination: .downloads, executor: executor)
        #expect(second == "Not done: screenshot declined." && count == 2)
    }

    @Test func screenshotRefusesSymlinksInTheDestinationPath() async throws {
        let fm = FileManager.default
        let root = try screenshotScratch()
        let real = root.appending(path: "owner")
        let alias = root.appending(path: "link")
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createSymbolicLink(at: alias, withDestinationURL: real)
        let image = try ControlSelfTest.grey().image
        for folder in [alias, alias.appending(path: "Wingsuit")] {
            do {
                _ = try await LocalScreenshot.store(image, in: folder)
                Issue.record("A symlink redirected a capture.")
            } catch {}
        }
        #expect(try fm.contentsOfDirectory(atPath: real.path).isEmpty)
    }

    @Test func screenshotReceiptIdentifiesOnlyTheSavedFile() {
        let url = URL(fileURLWithPath: "/private/account/Pictures/Wingsuit/Wingsuit-id.png")
        #expect(LocalScreenshot.receipt(for: url) == "Verified: saved Pictures/Wingsuit/Wingsuit-id.png")
    }

    @Test func screenshotScopeIsAnExplicitToolValue() {
        #expect(LocalScreenshot(rawValue: "display") == .display)
        #expect(LocalScreenshot(rawValue: "notes") == .notes)
        #expect(LocalScreenshot(rawValue: "region") == .region)
        #expect(LocalScreenshot(rawValue: "all") == nil)
    }

    @Test func screenshotRejectsInvalidAndPartlyOffscreenRectangles() {
        let size = CGSize(width: 100, height: 70)
        #expect(LocalScreenshot.validRegion(CGRect(origin: .zero, size: size), in: size))
        #expect(LocalScreenshot.validRegion(CGRect(x: 99, y: 69, width: 1, height: 1), in: size))
        for rect in [CGRect.zero, .null, .infinite,
                     CGRect(x: -1, y: 2, width: 10, height: 10), CGRect(x: 0, y: -1, width: 1, height: 3),
                     CGRect(x: 99, y: 0, width: 2, height: 1), CGRect(x: 0, y: 60, width: 1, height: 11),
                     CGRect(x: 9, y: 0, width: -1, height: 1), CGRect(x: 0, y: 8, width: 1, height: -1),
                     CGRect(x: 4.5, y: 2, width: 6, height: 3), CGRect(x: 1, y: 2, width: 2, height: 1.5),
                     CGRect(x: CGFloat.nan, y: 1, width: 2, height: 2),
                     CGRect(x: 1, y: 1, width: CGFloat.infinity, height: 2)] {
            #expect(!LocalScreenshot.validRegion(rect, in: size))
            #expect(LocalScreenshot.mappedRegion(rect, from: size, to: size) == nil)
        }
    }

    @Test func regionalCoordinatesUseThePreviewAndRoundInsideTheSelection() {
        let size = CGSize(width: 100, height: 70)
        let region = CGRect(x: 7, y: 5, width: 20, height: 11)
        let retina = LocalScreenshot.mappedRegion(region, from: size, to: CGSize(width: 200, height: 140))
        #expect(retina == CGRect(x: 14, y: 10, width: 40, height: 22))
        let rounded = LocalScreenshot.mappedRegion(region, from: size, to: CGSize(width: 225, height: 158))
        #expect(rounded == CGRect(x: 16, y: 12, width: 44, height: 24))
        #expect(LocalScreenshot.mappedRegion(region, from: .zero, to: size) == nil)
        #expect(LocalScreenshot.mappedRegion(region, from: size, to: .zero) == nil)
    }

    @Test func screenshotTargetIncludesDisplayGeometryFocusAndFilter() throws {
        var seen = try ControlSelfTest.grey()
        let display = seen.displayID, frame = seen.frame
        func matches(_ restricted: Bool, _ pid: pid_t?) -> Bool {
            LocalScreenshot.matches(seen, display: display, frame: frame, restricted: restricted, front: pid)
        }
        #expect(!matches(false, nil))
        seen.observedAppPID = 42
        #expect(matches(false, 42))
        #expect(!matches(false, 43))
        #expect(!matches(true, 42))
        seen.capturedFrontPID = 42
        #expect(matches(true, 42))
        #expect(!matches(false, 42))
        #expect(!matches(true, 43))
        #expect(!LocalScreenshot.matches(seen, display: display &+ 1, frame: frame, restricted: true, front: 42))
        #expect(!LocalScreenshot.matches(seen, display: display, frame: frame.offsetBy(dx: 1, dy: 0), restricted: true, front: 42))
    }

    @Test func regionUsesFreshPixelsAndRejectsLocalChanges() async throws {
        func picture(_ side: Int, background: CGFloat, patch: CGFloat) throws -> CGImage {
            let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                                 bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                 bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 0, green: background, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: side, height: side))
            // Quartz drawing starts at the bottom left. The tool's region starts at the top left.
            context.setFillColor(CGColor(red: patch, green: 0, blue: 1 - patch, alpha: 1))
            context.fill(CGRect(x: 0, y: side * 7 / 8, width: side / 8, height: side / 8))
            return try #require(context.makeImage())
        }
        let before = try picture(256, background: 0, patch: 1)
        let changedOutside = try picture(512, background: 1, patch: 1)
        let changedInside = try picture(512, background: 0, patch: 0)
        let corner = CGRect(x: 0, y: 0, width: 32, height: 32)
        let crop = await LocalScreenshot.checkedCrop(corner, original: before, fresh: changedOutside)
        #expect(crop?.width == 64 && crop?.height == 64)
        let stale = await LocalScreenshot.checkedCrop(corner, original: before, fresh: changedInside)
        #expect(stale == nil)
        let full = CGRect(x: 0, y: 0, width: 256, height: 256)
        let local = await LocalScreenshot.checkedCrop(full, original: before, fresh: changedInside)
        #expect(local == nil)
        let outside = await LocalScreenshot.checkedCrop(full.offsetBy(dx: 1, dy: 0), original: before, fresh: changedOutside)
        #expect(outside == nil)
    }

    @Test func privateScreenshotFile() async throws {
        let folder = try screenshotScratch()
        defer { try? FileManager.default.removeItem(at: folder) }
        let context = try #require(CGContext(data: nil, width: 64, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let id = UUID()
        let url = try await LocalScreenshot.store(image, in: folder, id: id)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect(attributes[.posixPermissions] as? Int == 0o600)
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let result = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(result.width == 64 && result.height == 32)
        do {
            _ = try await LocalScreenshot.store(image, in: folder, id: id)
            Issue.record("Overwrote a screenshot.")
        } catch { }
    }
}
