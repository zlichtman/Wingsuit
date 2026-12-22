import CoreGraphics
import Foundation
import ImageIO

/// `wingsuit-tools compare <before> <after>`: every PNG under `before` against the one with the
/// same name under `after`, pixel for pixel. Both are drawn into 8-bit sRGB first, so a picture
/// that is only encoded differently still counts as the same. Prints one line per picture that
/// differs (how many pixels, by how much at most, and where), then the count that match. Exits 1
/// when any picture differs or is missing.
enum ComparePictures {
    private struct Pixels {
        let width: Int, height: Int
        let bytes: [UInt8]
    }

    private static func pixels(_ url: URL) -> Pixels? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let width = image.width, height = image.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? Pixels(width: width, height: height, bytes: bytes) : nil
    }

    static func run(before: URL, after: URL) -> Int32 {
        let names = ((FileManager.default.enumerator(atPath: before.path)?.allObjects as? [String]) ?? [])
            .filter { $0.hasSuffix(".png") }.sorted()
        var same = 0
        for name in names {
            guard let a = pixels(before.appending(path: name)), let b = pixels(after.appending(path: name)) else {
                print("missing or unreadable: \(name)")
                continue
            }
            guard a.width == b.width, a.height == b.height else {
                print("\(name): \(a.width)x\(a.height) before, \(b.width)x\(b.height) after")
                continue
            }
            var differing = 0, largest = 0
            var box = (minX: Int.max, minY: Int.max, maxX: -1, maxY: -1)
            for index in stride(from: 0, to: a.bytes.count, by: 4) {
                var difference = 0
                for channel in 0..<4 {
                    difference = max(difference, abs(Int(a.bytes[index + channel]) - Int(b.bytes[index + channel])))
                }
                guard difference > 0 else { continue }
                differing += 1
                largest = max(largest, difference)
                let x = (index / 4) % a.width, y = (index / 4) / a.width
                box = (min(box.minX, x), min(box.minY, y), max(box.maxX, x), max(box.maxY, y))
            }
            if differing == 0 {
                same += 1
            } else {
                print("\(name): \(differing) of \(a.width * a.height) pixels differ, by at most \(largest) of 255, "
                      + "within x \(box.minX)-\(box.maxX), y \(box.minY)-\(box.maxY)")
            }
        }
        print("\(same) of \(names.count) pictures identical pixel for pixel")
        return same == names.count ? 0 : 1
    }
}
