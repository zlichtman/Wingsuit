import AppKit
import SwiftUI

/// Lobe Icons. Keep the asset data local so browsing providers makes no web requests.
struct ProviderMark: View {
    let name: String
    var size: CGFloat = 26

    static let images: [String: NSImage] = {
        let file = WingArt.resourceDirectory().appendingPathComponent("ProviderMarks.json")
        guard let data = try? Data(contentsOf: file),
              let icons = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return icons.compactMapValues { NSImage(data: Data($0.utf8)) }
    }()

    var body: some View {
        Group {
            if let image = Self.images[name] {
                Image(nsImage: image).renderingMode(.original)
                    .resizable().interpolation(.high).scaledToFit()
            } else {
                Image(systemName: "cpu").foregroundStyle(.black)
            }
        }
        .padding(size * 0.17).frame(width: size, height: size)
        .background(.white, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: size * 0.26).strokeBorder(.black.opacity(0.08)))
        .accessibilityHidden(true)
    }
}
