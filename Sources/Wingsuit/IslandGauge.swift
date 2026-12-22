import AppKit

/// The black shape macOS draws around the camera cutout, as it really is on screen right now.
/// AppKit's global coordinates.
struct IslandMeasure: Equatable {
    var minX: CGFloat
    var maxX: CGFloat
    var centerY: CGFloat
    var height: CGFloat

    var width: CGFloat { maxX - minX }
    var midX: CGFloat { (minX + maxX) / 2 }
}

/// What one look at the strip around the cutout found.
enum IslandReading: Equatable {
    /// Nothing drawn beyond the cutout itself, or nothing that can be read as an island (a dark
    /// menu bar, a full-screen app): rest on the cutout band.
    case bare
    /// The island, widened for music, a microphone or a call.
    case island(IslandMeasure)
    /// The island has opened into a large panel (the owner clicked it): get out of its way.
    case expanded
}

/// Measures that shape by looking at a thin strip of the screen around the cutout. macOS draws
/// the island (music, recording, calls) inside one full-screen system layer, so its size cannot
/// be read from window positions; it has to be seen. Checked again on 2026-12-17 (macOS 27.3,
/// Spotify open on a track) to see whether the window list alone could keep the recording light
/// off: every window touching the top 60 points was the menu bar (1736 by 45, layer 24) and
/// MenuBarAgent's single window covering the whole screen (1736 by 1133, layer 26); nothing had
/// the island's bounds, and no other app drew an island of its own. So the cropped stream stays.
enum IslandGauge {
    /// How much of the screen is looked at: this wide, centred on the cutout, from the top edge.
    static let stripSize = CGSize(width: 560, height: 48)

    /// Takes one picture of the strip, with Wingsuit's own windows left out, and reads it.
    /// Returns nil when no picture could be taken.
    static func look(displayID: CGDirectDisplayID, frame: CGRect, band: CGRect) async -> IslandReading? {
        let strip = strip(frame: frame, band: band)
        let source = source(of: strip, frame: frame)
        guard let image = try? await ScreenEyes.layoutPicture(displayID: displayID, rect: source, pixelSize: stripSize) else {
            return nil
        }
        return read(image, strip: strip, band: band)
    }

    /// The strip that is looked at, in AppKit's global coordinates.
    static func strip(frame: CGRect, band: CGRect) -> CGRect {
        CGRect(
            x: band.midX - stripSize.width / 2, y: frame.maxY - stripSize.height,
            width: stripSize.width, height: stripSize.height
        )
    }

    /// The same strip in the display's own points, from its top left, as a capture wants it.
    static func source(of strip: CGRect, frame: CGRect) -> CGRect {
        CGRect(x: strip.minX - frame.minX, y: 0, width: strip.width, height: strip.height)
    }

    /// Reads a picture of the strip: the island, the bare cutout, or the island opened into a
    /// panel too tall for the strip. One pixel per point; row 0 is the top of the screen.
    static func read(_ image: CGImage, strip: CGRect, band: CGRect) -> IslandReading {
        if let island = measure(image, strip: strip, band: band) { return .island(island) }
        guard let pixels = pixels(of: image) else { return .bare }
        let width = Int(stripSize.width), height = Int(stripSize.height)
        // An opened island is black from the middle of the cutout down past the bottom of the
        // strip. Along the cutout's middle row, above whatever the panel shows, it is one black
        // shape with two ends inside the strip, and the menu bar just past each end is not black.
        // A black wallpaper seen through the menu bar fails both tests: its black runs out of the
        // strip or stops at a menu title with more black beyond. A window whose top meets the
        // menu bar near the notch is below that row and changes nothing. On a black desktop a
        // real opened island cannot be told apart, and the wings stay over it, which is far
        // better than their vanishing whenever the desktop happens to look like one.
        let cx = Int((band.midX - strip.minX).rounded())
        let cy = Int(Tuning.pillCenterFromTop.rounded())
        for y in cy..<height where !pixels.black(cx, y) { return .bare }
        var left = cx, right = cx
        while pixels.black(left - 1, cy) { left -= 1 }
        while pixels.black(right + 1, cy) { right += 1 }
        guard left > 8, right < width - 9, right - left >= 30 else { return .bare }
        for step in 1...6 where pixels.black(left - step, cy) || pixels.black(right + step, cy) { return .bare }
        return .expanded
    }

    /// The strip's pixels, one per point, for asking which are black.
    private struct Pixels {
        var bytes: [UInt8]
        var width: Int
        var height: Int

        func black(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, x < width, y >= 0, y < height else { return false }
            let i = (y * width + x) * 4
            return bytes[i] <= 10 && bytes[i + 1] <= 10 && bytes[i + 2] <= 10
        }
    }

    private static func pixels(of image: CGImage) -> Pixels? {
        let width = Int(stripSize.width), height = Int(stripSize.height)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? Pixels(bytes: bytes, width: width, height: height) : nil
    }

    /// One pixel per point. Row 0 is the top of the screen.
    static func measure(_ image: CGImage, strip: CGRect, band: CGRect) -> IslandMeasure? {
        let width = Int(stripSize.width), height = Int(stripSize.height)
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }

        func black(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, x < width, y >= 0, y < height else { return false }
            let i = (y * width + x) * 4
            return pixels[i] <= 10 && pixels[i + 1] <= 10 && pixels[i + 2] <= 10
        }

        // Up and down from the middle of the cutout: the shape's own height.
        let cx = Int((band.midX - strip.minX).rounded())
        let cy = Int(Tuning.pillCenterFromTop.rounded())
        guard black(cx, cy) else { return nil }
        var top = cy, bottom = cy
        while black(cx, top - 1) { top -= 1 }
        while black(cx, bottom + 1) { bottom += 1 }
        let tall = bottom - top + 1
        guard tall >= 16, tall <= 44 else { return nil }

        // Outwards along three rows. Whatever the island shows (album art, the orange dot, a
        // microphone) sits inside it, so the rows just inside its top and bottom edges stay black
        // along its whole length, and the middle row reaches the tips of its rounded ends.
        let rows = [top + 2, (top + bottom) / 2, bottom - 2]
        func inside(_ x: Int) -> Bool { rows.contains { black(x, $0) } }
        var left = cx, right = cx
        var gap = 0
        var x = cx - 1
        while x >= 0, gap <= 3 {
            if inside(x) { left = x; gap = 0 } else { gap += 1 }
            x -= 1
        }
        gap = 0
        x = cx + 1
        while x < width, gap <= 3 {
            if inside(x) { right = x; gap = 0 } else { gap += 1 }
            x += 1
        }
        // Reaching the edge of the strip means the black is not an island: a dark menu bar.
        guard left > 3, right < width - 4, right - left + 1 >= 30 else { return nil }

        // Two simultaneous activities can split the island into a pill and a separate
        // round bubble. Follow its outer edge without treating a nearby menu glyph as
        // another activity. The icon in the middle may be bright, so sample the rim.
        func withBubble(from edge: Int, toward step: Int) -> Int {
            let midY = (top + bottom) / 2
            guard tall >= 24,
                  let distance = (5...(Int(Tuning.voidJoin) + 1)).first(where: { black(edge + step * $0, midY) })
            else { return edge }
            let near = edge + step * distance
            for diameter in ((tall - 4)...(tall + 4)).reversed() {
                let far = near + step * (diameter - 1)
                guard far > 3, far < width - 4, black(far, midY), !black(far + step, midY) else { continue }
                let midX = (near + far) / 2
                let radius = diameter / 2
                // The top and bottom have black rims but all four corners are
                // clear. A square album tile inside the circle can reach diagonals.
                let round = [-1, 1].allSatisfy { sign in
                    let rimY = midY + sign * (radius - 2)
                    return black(midX, rimY) && !black(midX, midY + sign * (radius + 2)) &&
                        black(midX + sign * (radius - 2), midY) &&
                        !black(near + step * 2, rimY) && !black(far - step * 2, rimY)
                }
                if round { return far }
            }
            return edge
        }
        left = withBubble(from: left, toward: -1)
        right = withBubble(from: right, toward: 1)

        return IslandMeasure(
            minX: strip.minX + CGFloat(left),
            maxX: strip.minX + CGFloat(right + 1),
            centerY: strip.maxY - CGFloat(top + bottom + 1) / 2,
            height: CGFloat(tall)
        )
    }
}
