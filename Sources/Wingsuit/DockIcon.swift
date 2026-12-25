import AppKit
import ApplicationServices

private extension Tuning {
    static let dockLookupLimit: Duration = .milliseconds(75)
    static let dockRefreshLimit: Duration = .milliseconds(40)
    static let dockAXTimeout: Float = 0.025
}

/// The Dock icon as the wings' home: where it is, how big it is, and how it looks while the
/// wings are away.
@MainActor
enum DockIcon {
    /// Where the icon is: its centre in AppKit's global coordinates, and the Dock's tile size.
    struct Place: Equatable, Sendable {
        var center: CGPoint
        var tile: CGFloat
    }

    private static let homeXKey = "homeX"
    private static let homeYKey = "homeY"
    private static let homeTileKey = "homeTile"
    private static let homeDisplayKey = "homeDisplay"
    private static let homeEdgeKey = "homeEdge"
    /// Whether the saved place was measured (Accessibility or a picture of the Dock) rather than
    /// guessed from where the pointer was.
    private static let homeExactKey = "homeExact"

    /// Shows the empty tile while the wings are away, and the full icon when they are home.
    static func setDetached(_ detached: Bool, resources: URL) {
        if detached, let empty = NSImage(contentsOf: resources.appendingPathComponent("AppIconEmpty.png")) {
            NSApp.applicationIconImage = empty
        } else {
            NSApp.applicationIconImage = nil
        }
    }

    /// Snapshot all AppKit geometry on the main actor before asking the Dock or reading pixels.
    struct Layout: Equatable, Sendable {
        enum Edge: String, Sendable { case bottom, left, right }
        let displayID: CGDirectDisplayID
        let frame: CGRect
        let edge: Edge
        let reserved: CGFloat
        let tile: CGFloat

        @MainActor
        static func current(on screen: NSScreen) -> Self {
            let frame = screen.frame, visible = screen.visibleFrame
            let preferences = UserDefaults(suiteName: "com.apple.dock")
            let size = preferences?.double(forKey: "tilesize") ?? 0
            let bottom = visible.minY - frame.minY
            let left = visible.minX - frame.minX, right = frame.maxX - visible.maxX
            // An auto-hidden Dock doesn't reserve a strip. Its preferred edge still matters.
            let edge: Edge
            if bottom > 8 { edge = .bottom }
            else if left > 8 { edge = .left }
            else if right > 8 { edge = .right }
            else { edge = Edge(rawValue: preferences?.string(forKey: "orientation") ?? "") ?? .bottom }
            let reserved = switch edge {
            case .bottom: bottom
            case .left: left
            case .right: right
            }
            return Layout(displayID: screen.displayID, frame: frame, edge: edge, reserved: reserved,
                          tile: size > 0 ? size : 64)
        }

        private func inset(_ point: CGPoint) -> CGFloat {
            switch edge {
            case .bottom: point.y - frame.minY
            case .left: point.x - frame.minX
            case .right: frame.maxX - point.x
            }
        }

        /// Discard coordinates on another display, under a hidden Dock or left behind
        /// by a Dock that moved to a different edge.
        func contains(_ place: Place) -> Bool {
            place.tile.isFinite && place.tile > 0 && frame.contains(place.center)
                && inset(place.center) <= max(reserved, tile * 1.5)
        }

        func estimate(pointer: CGPoint, saved: Place?) -> Place {
            let overDock = frame.contains(pointer) && inset(pointer) < (reserved > 8 ? reserved : tile * 1.5)
            if let saved, contains(saved) {
                let delta = edge == .bottom ? pointer.x - saved.center.x : pointer.y - saved.center.y
                if !overDock || abs(delta) <= saved.tile / 2 { return saved }
            }
            let distance = reserved > 8 ? reserved / 2 : tile * 0.62
            let center = switch edge {
            case .bottom: CGPoint(x: overDock ? pointer.x : frame.midX, y: frame.minY + distance)
            case .left: CGPoint(x: frame.minX + distance, y: overDock ? pointer.y : frame.midY)
            case .right: CGPoint(x: frame.maxX - distance, y: overDock ? pointer.y : frame.midY)
            }
            return Place(center: center, tile: tile)
        }
    }

    /// Give Accessibility and the optional Dock strip one shared deadline. Always try a fresh
    /// measurement first, even if we have the last exact position from a previous flight.
    static func measuredPlace(on screen: NSScreen, pointer: CGPoint) async -> Place {
        let start = ContinuousClock.now
        let layout = Layout.current(on: screen)
        let saved = savedPlace(in: layout)
        let estimate = layout.estimate(pointer: pointer, saved: saved)
        let hasExact = saved == estimate && UserDefaults.standard.bool(forKey: homeExactKey)
        let deadline = start + (hasExact ? Tuning.dockRefreshLimit : Tuning.dockLookupLimit)
        let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
        let primaryHeight = NSScreen.screens.first?.frame.height
        let measured = await lookup(until: deadline) {
            if let dock, let primaryHeight,
               let exact = accessibilityPlace(dock: dock, primaryHeight: primaryHeight), layout.contains(exact) {
                return exact
            }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
            return await placeInPicture(layout, nearX: estimate.center.x)
        }
        let current = Layout.current(on: screen)
        guard layout == current else { return current.estimate(pointer: pointer, saved: savedPlace(in: current)) }
        if let measured, layout.contains(measured) {
            remember(measured, in: layout, exact: true)
            return measured
        }
        // Preserve a pointer-based estimate for a return without either permission.
        if saved != estimate { remember(estimate, in: layout, exact: false) }
        return estimate
    }

    /// A slow AX call or capture may finish after the timeout. Only the caller can update
    /// the saved icon position, and it never waits for a cancelled system call to unwind.
    static func lookup(until deadline: ContinuousClock.Instant,
                       measure: @escaping @Sendable () async -> Place?) async -> Place? {
        guard !Task.isCancelled, ContinuousClock.now < deadline else { return nil }
        let (results, sender) = AsyncStream<Place>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let worker = Task.detached(priority: .userInitiated) {
            defer { sender.finish() }
            guard !Task.isCancelled, let place = await measure(), !Task.isCancelled else { return }
            sender.yield(place)
        }
        let timer = Task {
            try? await Task.sleep(until: deadline, clock: .continuous)
            sender.finish()
        }
        defer { timer.cancel(); worker.cancel(); sender.finish() }
        for await result in results {
            return !Task.isCancelled && ContinuousClock.now < deadline ? result : nil
        }
        return nil
    }

    private static func remember(_ place: Place, in layout: Layout, exact: Bool) {
        let defaults = UserDefaults.standard
        defaults.set(Double(place.center.x), forKey: homeXKey)
        defaults.set(Double(place.center.y), forKey: homeYKey)
        defaults.set(Double(place.tile), forKey: homeTileKey)
        defaults.set(Int(layout.displayID), forKey: homeDisplayKey)
        defaults.set(layout.edge.rawValue, forKey: homeEdgeKey)
        defaults.set(exact, forKey: homeExactKey)
    }

    private static func savedPlace(in layout: Layout) -> Place? {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: homeXKey) != nil,
              defaults.string(forKey: homeEdgeKey).map({ $0 == layout.edge.rawValue }) ?? true,
              defaults.object(forKey: homeDisplayKey) == nil || defaults.integer(forKey: homeDisplayKey) == Int(layout.displayID)
        else { return nil }
        let center = CGPoint(x: defaults.double(forKey: homeXKey), y: defaults.double(forKey: homeYKey))
        let tile = defaults.double(forKey: homeTileKey)
        let place = Place(center: center, tile: tile > 0 ? tile : layout.tile)
        return layout.contains(place) && abs(tile - layout.tile) < layout.tile * 0.35 ? place : nil
    }

    // MARK: - Measuring

    /// Finds the icon's cobalt tile in a picture of the Dock along the bottom of the screen: the
    /// run of cobalt columns nearest `nearX`. Nil if the Dock is elsewhere or hidden, if Wingsuit
    /// may not see the screen, or if nothing icon-sized and cobalt is there.
    private nonisolated static func placeInPicture(_ layout: Layout, nearX: CGFloat) async -> Place? {
        guard layout.edge == .bottom, layout.reserved > 8, ScreenEyes.isAllowed else { return nil }
        let frame = layout.frame, reserved = layout.reserved, tileSize = layout.tile
        // The Dock's reserved strip and half an icon above it, since icons can reach past it. In
        // the display's own points, from its top left.
        let strip = min(frame.height, reserved + tileSize * 0.5)
        let rect = CGRect(x: 0, y: frame.height - strip, width: frame.width, height: strip)
        guard let image = try? await ScreenEyes.layoutPicture(displayID: layout.displayID, rect: rect, pixelSize: rect.size),
              !Task.isCancelled else {
            return nil
        }
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        // The icon's tile, full or empty: strongly blue with little red or green.
        func cobalt(_ x: Int, _ y: Int) -> Bool {
            let i = (y * width + x) * 4
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            return b > 150 && r < 100 && g < 100 && b - max(r, g) > 105
        }
        let scale = CGFloat(width) / rect.width
        var columns = [Int](repeating: 0, count: width)
        for y in 0..<height { for x in 0..<width where cobalt(x, y) { columns[x] += 1 } }
        let enough = max(3, height / 8)
        var runs: [Range<Int>] = []
        var start: Int?
        for x in 0...width {
            let on = x < width && columns[x] >= enough
            if on, start == nil { start = x }
            if !on, let begun = start { runs.append(begun..<x); start = nil }
        }
        let hint = (nearX - frame.minX) * scale
        let plausible = runs.filter { CGFloat($0.count) >= CGFloat(height) * 0.3 && CGFloat($0.count) <= CGFloat(height) * 1.1 }
        guard let best = plausible.min(by: {
            abs(CGFloat($0.lowerBound + $0.upperBound) / 2 - hint) < abs(CGFloat($1.lowerBound + $1.upperBound) / 2 - hint)
        }) else { return nil }
        var top = height, bottom = -1
        for y in 0..<height {
            let count = best.reduce(0) { $0 + (cobalt($1, y) ? 1 : 0) }
            if count >= best.count / 4 { top = min(top, y); bottom = max(bottom, y) }
        }
        // Touching the edge of the picture means part of it was cut off.
        guard bottom >= top, top > 0, bottom < height - 1 else { return nil }
        let squircle = CGFloat(best.count) / scale
        let center = CGPoint(
            x: frame.minX + CGFloat(best.lowerBound + best.upperBound) / 2 / scale,
            y: frame.minY + strip - CGFloat(top + bottom + 1) / 2 / scale
        )
        let measuredTile = squircle / iconSquircle
        // A tile far from the Dock's own size means something else was found.
        guard abs(measuredTile - tileSize) < tileSize * 0.35 else { return nil }
        debugLog("dock icon seen at \(Int(center.x)), \(Int(center.y)), tile \(Int(measuredTile))")
        return Place(center: center, tile: measuredTile)
    }

    /// The opaque tile's share of the icon's canvas, from the artwork (see Scripts/icon-geometry.sh).
    private nonisolated static let iconSquircle: CGFloat = 0.80469

    /// Asks the Dock where our icon is. Nil without Accessibility permission; never asks for it.
    private nonisolated static func accessibilityPlace(dock: pid_t, primaryHeight: CGFloat) -> Place? {
        guard ControlAccess.allows("com.apple.dock") else { return nil }
        let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Wingsuit"
        let application = AXUIElementCreateApplication(dock)
        for list in children(of: application) {
            for item in children(of: list) {
                guard !Task.isCancelled else { return nil }
                AXUIElementSetMessagingTimeout(item, Tuning.dockAXTimeout)
                var title: CFTypeRef?
                AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &title)
                guard (title as? String) == name else { continue }
                var position = CGPoint.zero
                var size = CGSize.zero
                guard let rawPosition = axValue(of: item, kAXPositionAttribute),
                      let rawSize = axValue(of: item, kAXSizeAttribute),
                      AXValueGetValue(rawPosition, .cgPoint, &position),
                      AXValueGetValue(rawSize, .cgSize, &size)
                else { continue }
                // Accessibility measures from the top left of the main screen.
                let center = CGPoint(x: position.x + size.width / 2, y: primaryHeight - (position.y + size.height / 2))
                return Place(center: center, tile: size.width)
            }
        }
        return nil
    }

    private nonisolated static func children(of element: AXUIElement) -> [AXUIElement] {
        guard !Task.isCancelled else { return [] }
        AXUIElementSetMessagingTimeout(element, Tuning.dockAXTimeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private nonisolated static func axValue(of element: AXUIElement, _ attribute: String) -> AXValue? {
        var raw: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &raw) == .success,
              let raw, CFGetTypeID(raw) == AXValueGetTypeID()
        else { return nil }
        return (raw as! AXValue)
    }
}
