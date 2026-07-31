import SwiftUI

// JetBrains Mono ships in Resources/Fonts and is registered by
// ATSApplicationFontsPath. A bare `swift build` binary has no bundle, so every
// face falls back to the system monospace rather than rendering nothing.
extension Font {
    private static func jb(_ size: CGFloat, _ style: Font.TextStyle, _ face: String = "JetBrainsMono-Regular") -> Font {
        guard NSFont(name: face, size: size) != nil else {
            return .system(style, design: .monospaced)
        }
        return .custom(face, size: size, relativeTo: style)
    }

    static let techLargeTitle = jb(22, .title, "JetBrainsMono-Bold")
    static let techTitle = jb(23, .title3, "JetBrainsMono-Medium")
    static let techHeadline = jb(12, .headline, "JetBrainsMono-Bold")
    static let techBody = jb(12, .body)
    static let techBodyStrong = jb(12, .body, "JetBrainsMono-Medium")
    static let techSubheadline = jb(11, .subheadline)
    static let techFootnote = jb(10, .footnote)
    static let techCaption = jb(9.5, .caption)
}
