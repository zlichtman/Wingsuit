import AppKit
import ImageIO
import WingsuitKernel
import UniformTypeIdentifiers

enum LocalScreenshot: String, Sendable {
    case display, notes, region

    /// Only an owner-picked folder can extend the three named destinations.
    /// Bind it to the directory itself so a moved or replaced folder fails closed.
    struct ChosenFolder: Codable, Equatable, Sendable {
        static let key = "captureFolder"
        let url: URL
        private let device: dev_t
        private let inode: ino_t

        init?(_ url: URL) {
            guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains(where: { $0.isNewline }),
                  url.path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { return nil }
            self.url = url
            device = info.st_dev
            inode = info.st_ino
        }

        func openDirectory() throws -> Int32 {
            guard url.isFileURL else { throw CocoaError(.fileWriteNoPermission) }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
            guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
                close(fd)
                throw CocoaError(.fileWriteNoPermission)
            }
            return fd
        }

        var displayPath: String { (url.path as NSString).abbreviatingWithTildeInPath }
    }

    enum Destination: Equatable, Sendable {
        case pictures, downloads, desktop, chosen(ChosenFolder)

        static let named: [String: Self] = ["pictures": .pictures, "downloads": .downloads, "desktop": .desktop]
        static let unavailable = "Not done: choose an available capture folder in Settings → Permissions."

        init?(rawValue: String) {
            guard let match = Self.named[rawValue] else { return nil }
            self = match
        }

        static func resolve(_ requested: String?, defaults: UserDefaults = .standard) -> Self? {
            if let requested { return Self(rawValue: requested) }
            guard defaults.object(forKey: ChosenFolder.key) != nil else { return .pictures }
            guard let data = defaults.data(forKey: ChosenFolder.key),
                  let chosen = try? JSONDecoder().decode(ChosenFolder.self, from: data) else { return nil }
            return .chosen(chosen)
        }

        var selection: ChosenFolder? {
            if case .chosen(let value) = self { return value }
            return nil
        }

        // Keep custom paths out of tool results, history and model context.
        var receiptLabel: String { selection == nil ? label : "Chosen Folder" }
        static func recognizes(_ receipt: String) -> Bool {
            receipt.hasPrefix("Verified: saved Chosen Folder/") ||
                named.values.contains { receipt.hasPrefix("Verified: saved " + $0.label + "/") }
        }

        var folder: URL {
            switch self {
            case .pictures: URL.picturesDirectory.appending(path: "Wingsuit", directoryHint: .isDirectory)
            case .downloads: URL.downloadsDirectory
            case .desktop: URL.desktopDirectory
            case .chosen(let folder): folder.url
            }
        }

        var label: String {
            switch self {
            case .pictures: "Pictures/Wingsuit"
            case .downloads: "Downloads"
            case .desktop: "Desktop"
            case .chosen(let folder): folder.displayPath
            }
        }
    }

    /// Only the Allow button grants this. A fresh ID prevents a later grant
    /// from authorizing a capture that was in flight when consent was revoked.
    struct Consent: Codable, Equatable, Sendable {
        static let key = "stillScreenshotConsent"
        private let id: UUID
        let folder: ChosenFolder
        let frontAppOnly: Bool

        init?(for destination: Destination, frontAppOnly: Bool) {
            switch destination {
            case .pictures:
                // Create the default folder on explicit approval, never on setup load.
                guard let fd = try? LocalScreenshot.directory(destination.folder) else { return nil }
                close(fd)
            case .chosen: break
            case .desktop, .downloads: return nil
            }
            guard let live = ChosenFolder(destination.folder),
                  destination.selection == nil || destination.selection == live else { return nil }
            id = UUID()
            folder = live
            self.frontAppOnly = frontAppOnly
        }

        static func matching(_ requested: URL, defaults: UserDefaults = .standard) -> Self? {
            guard let data = defaults.data(forKey: key),
                  let grant = try? JSONDecoder().decode(Self.self, from: data),
                  grant.frontAppOnly == ScreenEyes.restrictScreenshots(in: defaults),
                  let configured = Destination.resolve(nil, defaults: defaults),
                  configured.folder.path == grant.folder.url.path,
                  configured.selection == nil || configured.selection == grant.folder,
                  requested.path == grant.folder.url.path,
                  let fd = try? grant.folder.openDirectory() else { return nil }
            close(fd)
            return grant
        }
    }

    static let reviewInterrupted = "Not run: screenshot review interrupted. Recheck the updated request before proposing a fresh capture."

    /// Ephemeral, held only by this invocation of the runner. Never restore
    /// this grant from History or a paused task.
    @MainActor final class TaskAccess {
        struct Scope: Equatable {
            let app: pid_t
            let display: CGDirectDisplayID
            let frontOnly: Bool
            let kind: LocalScreenshot
            let region: CGRect?
            let folder: ChosenFolder
        }
        var approved: Scope?
        var retriedTarget = false
    }

    @MainActor static func review(subject: String, destination: Destination, executor: Executor,
                                  forTask: Bool = false) async -> String? {
        let folder = destination.folder == URL.desktopDirectory ? "Desktop" :
            destination.folder == URL.downloadsDirectory ? "Downloads" : destination.label
        let question = forTask
            ? "Save \(subject) to \(folder) for this task?"
            : "Save \(subject) to \(folder)?"
        let request = Approval(question: question, verb: "Save")
        switch await executor.approve(request) {
        case .approved: return nil
        case .withdrawn: return reviewInterrupted
        case .declined: return "Not done: screenshot declined."
        }
    }

    @MainActor func save(on screen: NSScreen, canvas: Canvas, executor: Executor,
                         region: CGRect? = nil, sighting: Sighting? = nil, destination: Destination = .pictures,
                         access: TaskAccess? = nil) async -> String {
        let frame = screen.frame
        let display = screen.displayID
        let scale = screen.backingScaleFactor
        let native = CGSize(width: (frame.width * scale).rounded(), height: (frame.height * scale).rounded())
        if self == .region {
            guard let region, let sighting,
                  Self.mappedRegion(region, from: sighting.pixelSize, to: native) != nil
            else { return "Not done: select a whole rectangle inside the latest screenshot in pixel coordinates." }
        } else if region != nil {
            return "Not done: choose region to save a rectangle."
        }
        guard !executor.dryRun else { return "Practice: would save a screenshot." }
        let restricted = ScreenEyes.frontAppOnly
        // Model observations exclude the overlay notes. Do not add them to a selected area.
        let ids = self == .region ? [] : canvas.noteWindows(on: screen)
        let notesOnly = self == .notes
        guard !notesOnly || (!restricted && !ids.isEmpty && canvas.allNotesVisible(on: screen)) else {
            return "Not done: notes must be on one display and full display capture enabled."
        }
        let subject = region != nil ? "this area" : notesOnly ? "the visible notes" :
            restricted ? "the front app" : "the full display"
        func changed() -> String {
            guard let access, !access.retriedTarget else {
                return "Not done: the screenshot target changed. No file was saved."
            }
            access.retriedTarget = true
            return "Not run: screenshot target changed. Inspect the fresh picture, locate the requested content again and retry once. No file was saved."
        }
        guard let app = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return changed() }
        func current() -> Bool {
            guard !Task.isCancelled, !executor.redirected(), !executor.dryRun, executor.controlMode().controlsMac,
                  ScreenEyes.frontAppOnly == restricted, ScreenEyes.isAllowed,
                  app == NSWorkspace.shared.frontmostApplication?.processIdentifier,
                  let active = NSScreen.screens.first(where: { $0.displayID == display }),
                  active.frame == frame, active.backingScaleFactor == scale else { return false }
            if let sighting {
                guard Self.matches(sighting, display: display, frame: frame, restricted: restricted, front: app),
                      !(executor.ownerActiveAt().map { $0 > sighting.capturedAt } ?? false) else { return false }
            }
            return self == .region || (ids == canvas.noteWindows(on: screen) && (!notesOnly || canvas.allNotesVisible(on: screen)))
        }
        guard current() else { return changed() }
        let watch: FrontAppCapture?
        if self == .region && app != getpid() {
            guard let focus = try? await FrontAppCapture.begin(), focus.target.pid == app else { return changed() }
            watch = focus
        } else { watch = nil }
        func unchanged() -> Bool {
            do { try watch?.verify() } catch { return false }
            return current()
        }
        guard unchanged() else { return changed() }
        let consent = Consent.matching(destination.folder)
        func scope() -> TaskAccess.Scope? {
            guard let folder = ChosenFolder(destination.folder),
                  destination.selection == nil || destination.selection == folder else { return nil }
            return TaskAccess.Scope(app: app, display: display, frontOnly: restricted, kind: self,
                                    region: region, folder: folder)
        }
        let previous = scope()
        let reusable = access != nil && previous != nil && access?.approved == previous
        if consent == nil, !reusable,
           let issue = await Self.review(subject: subject, destination: destination, executor: executor,
                                         forTask: access != nil) { return issue }
        guard unchanged(), previous == nil || previous == scope() else { return changed() }
        if consent == nil, let previous { access?.approved = previous }
        do {
            let fresh = try await ScreenEyes.localPicture(on: screen, noteIDs: ids, notesOnly: notesOnly)
            guard unchanged() else { return changed() }
            let image: CGImage
            if self == .region {
                guard let region, let sighting, CGFloat(fresh.width) == native.width, CGFloat(fresh.height) == native.height,
                      let crop = await Self.checkedCrop(region, original: sighting.image, fresh: fresh),
                      unchanged() else { return changed() }
                image = crop
            } else { image = fresh }
            let saved = try await Self.store(image, in: destination.folder,
                                             selection: destination.selection ?? previous?.folder, consent: consent)
            if consent == nil, unchanged(), let granted = scope(), previous == nil || granted == previous {
                access?.approved = granted
            }
            access?.retriedTarget = false
            return Self.receipt(for: saved, destination: destination)
        } catch is ConsentChanged {
            return "Not done: screenshot permission changed. Check Settings → Permissions."
        } catch { return "Not done: check Screen Recording and \(destination.receiptLabel) access." }
    }

    static func matches(_ seen: Sighting, display: CGDirectDisplayID, frame: CGRect,
                        restricted: Bool, front: pid_t?) -> Bool {
        seen.displayID == display && seen.frame == frame && seen.stillTargets(front)
            && restricted == (seen.capturedFrontPID != nil)
    }

    static func validRegion(_ rect: CGRect, in size: CGSize) -> Bool {
        let dimensions = [rect.origin.x, rect.origin.y, rect.size.width, rect.size.height, size.width, size.height]
        return dimensions.allSatisfy { $0.isFinite && $0.rounded() == $0 && $0 >= 0 }
            && rect.size.width > 0 && rect.size.height > 0
            && rect.maxX <= size.width && rect.maxY <= size.height
    }

    /// Both images use the top left as origin. Their axes may have rounded independently.
    /// Round fractional edges inward so an adjacent unselected pixel cannot enter the file.
    static func mappedRegion(_ region: CGRect, from source: CGSize, to destination: CGSize) -> CGRect? {
        guard validRegion(region, in: source), destination.width > 0, destination.height > 0,
              destination.width.isFinite, destination.height.isFinite
        else { return nil }
        let x = (region.minX * destination.width / source.width).rounded(.up)
        let y = (region.minY * destination.height / source.height).rounded(.up)
        let right = (region.maxX * destination.width / source.width).rounded(.down)
        let bottom = (region.maxY * destination.height / source.height).rounded(.down)
        let pixels = CGRect(x: x, y: y, width: right - x, height: bottom - y)
        return validRegion(pixels, in: destination) ? pixels : nil
    }

    /// Compare just the selected area. Downsampling absorbs normal differences between the
    /// preview and native resolution. A changed colour or a large local change also counts.
    @concurrent static func checkedCrop(_ region: CGRect, original: CGImage, fresh: CGImage) async -> CGImage? {
        let source = CGSize(width: original.width, height: original.height)
        let destination = CGSize(width: fresh.width, height: fresh.height)
        guard !Task.isCancelled, let pixels = mappedRegion(region, from: source, to: destination),
              let before = original.cropping(to: region), let after = fresh.cropping(to: pixels),
              CGFloat(after.width) == pixels.width, CGFloat(after.height) == pixels.height else { return nil }
        let width = min(512, max(1, before.width / 2))
        let height = min(512, max(1, before.height / 2))
        func samples(_ image: CGImage) -> [UInt8]? {
            var bytes = [UInt8](repeating: 0, count: width * height * 4)
            let rendered = bytes.withUnsafeMutableBytes { buffer in
                guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                      let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.interpolationQuality = .high
                context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
                return true
            }
            return rendered ? bytes : nil
        }
        guard let old = samples(before), let new = samples(after) else { return nil }
        var total = 0
        for y in stride(from: 0, to: height, by: 16) {
            guard !Task.isCancelled else { return nil }
            for x in stride(from: 0, to: width, by: 16) {
                let right = min(x + 16, width), bottom = min(y + 16, height)
                var difference = 0
                for row in y..<bottom {
                    for column in x..<right {
                        let i = (row * width + column) * 4
                        var delta = 0
                        for j in i..<(i + 4) { delta = max(delta, abs(Int(old[j]) - Int(new[j]))) }
                        difference += delta
                    }
                }
                guard difference <= 36 * (right - x) * (bottom - y) else { return nil }
                total += difference
            }
        }
        return total <= 12 * width * height ? after : nil
    }

    /// An attachment step must be able to identify the exact capture even if
    /// another file was created later. Keep the account's home path private.
    static func receipt(for saved: URL, destination: Destination = .pictures) -> String {
        "Verified: saved \(destination.receiptLabel)/\(saved.lastPathComponent)"
    }

    /// Pin the destination while creating, verifying and (on failure) removing
    /// the capture. Refuse a symlink anywhere in the selected directory path.
    private static func directory(_ folder: URL) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY
        let descriptor = open(folder.path, flags)
        if descriptor >= 0 { return descriptor }
        guard errno == ENOENT else { throw CocoaError(.fileWriteNoPermission) }
        let name = folder.lastPathComponent
        guard !name.isEmpty, name != "/", name != ".", name != ".." else {
            throw CocoaError(.fileWriteNoPermission)
        }
        let parent = try directory(folder.deletingLastPathComponent())
        defer { close(parent) }
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw CocoaError(.fileWriteNoPermission) }
        let child = openat(parent, name, flags)
        guard child >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        return child
    }

    struct ConsentChanged: Error {}

    @concurrent static func store(_ image: CGImage, in folder: URL, id: UUID = UUID(),
                                  selection: ChosenFolder? = nil, consent: Consent? = nil) async throws -> URL {
        let data = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw ScreenEyes.Problem.noPicture }
        CGImageDestinationAddImage(writer, image, nil)
        guard CGImageDestinationFinalize(writer) else { throw ScreenEyes.Problem.noPicture }
        try Task.checkCancellation()
        func checkConsent() throws {
            if let consent, Consent.matching(folder) != consent { throw ConsentChanged() }
        }
        guard selection == nil || selection?.url == folder else { throw CocoaError(.fileWriteNoPermission) }
        try checkConsent()
        let directory = try (consent?.folder ?? selection)?.openDirectory() ?? Self.directory(folder)
        defer { close(directory) }
        let name = "Wingsuit-\(id.uuidString).png"
        let url = folder.appendingPathComponent(name)
        let fd = openat(directory, name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        func stillOurs() -> Bool {
            var written = stat(), current = stat()
            return fstat(fd, &written) == 0 && fstatat(directory, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
                written.st_dev == current.st_dev && written.st_ino == current.st_ino && written.st_nlink == 1
        }
        do {
            try checkConsent()
            try handle.write(contentsOf: data as Data)
            try handle.seek(toOffset: 0)
            try Task.checkCancellation()
            guard let bytes = try handle.read(upToCount: data.length), bytes.count == data.length,
                  let file = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetStatus(file) == .statusComplete,
                  let saved = CGImageSourceCreateImageAtIndex(file, 0, nil),
                  saved.width == image.width, saved.height == image.height, stillOurs() else {
                throw CocoaError(.fileWriteUnknown)
            }
            try Task.checkCancellation()
            try checkConsent()
            return url
        } catch {
            if stillOurs() { _ = unlinkat(directory, name, 0) }
            throw error
        }
    }
}
