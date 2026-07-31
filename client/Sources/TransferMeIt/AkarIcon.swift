import AppKit
import SwiftUI

// Vector PDFs from Resources/Icons, with an SF Symbol fallback so a bare
// `swift build` binary (no bundle) still renders.
struct AkarIcon: View {
    let name: String
    let fallback: String
    var size: CGFloat = 15

    var body: some View {
        if let image = Self.image(named: name) {
            Image(nsImage: image)
                .renderingMode(.template)
                .resizable()
                .frame(width: size, height: size)
        } else {
            Image(systemName: fallback)
        }
    }

    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor private static func image(named name: String) -> NSImage? {
        if let cached = cache[name] { return cached }
        guard let url = Bundle.main.url(forResource: name, withExtension: "pdf", subdirectory: "Icons"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        cache[name] = image
        return image
    }
}
