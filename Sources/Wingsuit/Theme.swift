import AppKit
import SwiftUI

enum WingPalette {
    static let color = Color(red: 0x11 / 255, green: 0x18 / 255, blue: 0xD9 / 255)
    static let ink = Color(red: 0xD9 / 255, green: 0xDA / 255, blue: 0xFA / 255)
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.64, green: 0.71, blue: 1, alpha: 1)
            : NSColor(srgbRed: 0.22, green: 0.28, blue: 0.79, alpha: 1)
    })
}

/// The appearance of Wingsuit's own chrome. Generated notes keep their chosen styles.
@MainActor
enum Theme {
    static var cobalt: Color { WingPalette.color }
    static let hex = "#1118D9"
    static var ink: Color { WingPalette.ink }
    static var tintStrength: Double { 0.6 }

    /// Set only when the views are drawn to a picture file, where the system's glass cannot be
    /// captured: a flat fill stands in for it so the layout can still be checked.
    static var standIn = false
    /// Check pictures only: draw the bar as if the pointer were over it.
    static var showHover = false
}

extension View {
    /// Wingsuit's surface in the given shape: tinted glass with a fine pale rule round it. The
    /// main bar takes a second, fainter rule inside the first, as on an engraved plate.
    @MainActor
    func wingGlass<S: InsettableShape>(in shape: S, doubleRule: Bool = false) -> some View {
        self
            .modifier(GlassOrStandIn(shape: shape))
            .overlay { shape.strokeBorder(Theme.ink.opacity(0.55), lineWidth: 1) }
            .overlay { if doubleRule { shape.inset(by: 3.5).strokeBorder(Theme.ink.opacity(0.22), lineWidth: 0.5) } }
    }
}

/// The tinted glass, or, when drawing check pictures (where glass cannot be captured), a flat
/// fill in its place.
private struct GlassOrStandIn<S: Shape>: ViewModifier {
    let shape: S

    func body(content: Content) -> some View {
        if Theme.standIn {
            content.background(shape.fill(Theme.cobalt.opacity(0.72)))
        } else {
            // The glass's own tint fades to grey whenever the window is not the active one, which
            // for a floating bar is most of the time, so the tint is laid over plain glass by
            // hand and stays the same whatever is in front.
            content
                .background(shape.fill(Theme.cobalt.opacity(Theme.tintStrength)))
                .glassEffect(.regular, in: shape)
        }
    }
}

/// Wingsuit's buttons: a pale capsule with dark lettering for the one thing to do next, a faint
/// one for everything else. Drawn here because the system's prominent style turns grey whenever
/// the bar is not the key window, which is most of the time.
struct InkButtonStyle: ButtonStyle {
    var prominent = true
    /// Approval verbs can include an entire control label.
    var wraps = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, prominent: prominent, wraps: wraps)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let wraps: Bool
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(prominent ? Theme.cobalt : Theme.ink)
                .lineLimit(wraps ? 5 : 1)
                .fixedSize(horizontal: false, vertical: wraps)
                .padding(.horizontal, 12)
                .padding(.vertical, wraps ? 4 : 0)
                .frame(minHeight: 24, maxHeight: wraps ? nil : 24)
                .background(Theme.ink.opacity(prominent ? 1 : 0.16), in: RoundedRectangle(cornerRadius: 12))
                .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
                .contentShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}
