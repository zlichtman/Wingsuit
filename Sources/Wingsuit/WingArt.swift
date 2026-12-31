import CoreGraphics
import Foundation
import ImageIO

/// One wing cut out of the engraved artwork, with the point where it joins a body.
struct WingImage {
    let image: CGImage
    let pixelSize: CGSize
    /// The root in pixels from the top left of the image.
    let rootPixel: CGPoint

    var aspect: CGFloat { pixelSize.width / pixelSize.height }

    /// The root as a layer anchor point: unit coordinates, origin at the bottom left.
    var anchor: CGPoint {
        CGPoint(x: rootPixel.x / pixelSize.width, y: 1 - rootPixel.y / pixelSize.height)
    }
}

/// The pair of wings, loaded from Resources. Scripts/make-art.sh produces the files.
struct WingArt {
    let left: WingImage
    let right: WingImage
    /// The gap between the two roots in the artwork, as a fraction of a wing's height.
    let naturalGapRatio: CGFloat
    /// Where the wings sit inside the Dock icon.
    let icon: IconPlacement

    /// The wings' place inside the Dock icon, as fractions of the tile's size (measured from the
    /// artwork by Scripts/icon-geometry.sh). `centerY` is measured up from the tile's centre.
    struct IconPlacement: Decodable {
        var centerX: CGFloat
        var centerY: CGFloat
        var wingHeight: CGFloat
        var rootGap: CGFloat
        var squircle: CGFloat
    }

    /// The wings exactly as the Dock icon draws them, for an icon centred at `center` with
    /// tiles `tile` points wide. Flights leave from and land on this.
    func dockPose(center: CGPoint, tile: CGFloat) -> WingPose {
        WingPose(
            center: CGPoint(x: center.x + icon.centerX * tile, y: center.y + icon.centerY * tile),
            wingHeight: icon.wingHeight * tile,
            rootGap: icon.rootGap * tile,
            lift: 0
        )
    }

    private struct File: Decodable {
        struct Wing: Decodable {
            let file: String
            let width: CGFloat
            let height: CGFloat
            let rootX: CGFloat
            let rootY: CGFloat
        }
        let left: Wing
        let right: Wing
        let naturalGap: CGFloat
        let icon: IconPlacement?
    }

    enum LoadError: Error, CustomStringConvertible {
        case missing(String)
        var description: String {
            switch self {
            case .missing(let what): "Wingsuit cannot find \(what). Run Scripts/make-art.sh."
            }
        }
    }

    static func load(from directory: URL) throws -> WingArt {
        let index = directory.appendingPathComponent("wings.json")
        guard let data = try? Data(contentsOf: index) else { throw LoadError.missing(index.path) }
        let file = try JSONDecoder().decode(File.self, from: data)

        func wing(_ spec: File.Wing) throws -> WingImage {
            let url = directory.appendingPathComponent(spec.file)
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil)
            else { throw LoadError.missing(url.path) }
            return WingImage(
                image: image,
                pixelSize: CGSize(width: spec.width, height: spec.height),
                rootPixel: CGPoint(x: spec.rootX, y: spec.rootY)
            )
        }

        let gapRatio = max(file.naturalGap, 0) / file.left.height
        let icon = file.icon ?? IconPlacement(centerX: 0, centerY: 0, wingHeight: 0.38, rootGap: gapRatio * 0.38, squircle: 0.80469)
        return WingArt(left: try wing(file.left), right: try wing(file.right), naturalGapRatio: gapRatio, icon: icon)
    }

    /// Where the resources are: inside the app bundle, or a folder named on the command line.
    static func resourceDirectory() -> URL {
        let arguments = CommandLine.arguments
        if let flag = arguments.firstIndex(of: "--resources"), flag + 1 < arguments.count {
            return URL(fileURLWithPath: arguments[flag + 1], isDirectory: true)
        }
        if let bundled = Bundle.main.resourceURL,
           FileManager.default.fileExists(atPath: bundled.appendingPathComponent("wings.json").path) {
            return bundled
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent("Resources", isDirectory: true)
    }
}
