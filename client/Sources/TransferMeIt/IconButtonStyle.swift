import SwiftUI

// Icon buttons in the panel have no chrome, so hover is the only thing telling
// you they are buttons at all: they brighten, swell slightly and take a soft
// backing, then dip on press.
struct IconButtonStyle: ButtonStyle {
    var tint: Color?

    func makeBody(configuration: Configuration) -> some View {
        HoverBody(configuration: configuration, tint: tint)
    }

    // The name `Body` would satisfy ButtonStyle's own associated type, so this
    // one has to stay distinct and internal.
    struct HoverBody: View {
        let configuration: Configuration
        let tint: Color?
        @State private var hovering = false

        var body: some View {
            configuration.label
                .foregroundStyle(tint ?? (hovering ? Color.primary : Color.secondary))
                .padding(4)
                .background {
                    Circle()
                        .fill(.quaternary)
                        .opacity(hovering ? 1 : 0)
                }
                .scaleEffect(configuration.isPressed ? 0.85 : (hovering ? 1.12 : 1))
                .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hovering)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }
    }
}

extension ButtonStyle where Self == IconButtonStyle {
    static var icon: IconButtonStyle { IconButtonStyle() }
    static func icon(tint: Color) -> IconButtonStyle { IconButtonStyle(tint: tint) }
}
