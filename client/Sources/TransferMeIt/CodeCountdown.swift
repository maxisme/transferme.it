import SwiftUI

// The code itself is the countdown: it drains from the right as time runs out,
// leaving a ghosted outline behind. Nothing extra in the row, and the exact
// time is a tooltip rather than a label.
//
// A new code rains in first, letter by letter. Both states render through the
// same per-character layout — swapping between a single Text and a stack of
// them shifts the glyphs a hair, which lands as a snap when the fall settles.
struct CodeCountdown: View {
    let code: String
    let issuedAt: Date
    let expiresAt: Date

    @State private var revealStart: Date?

    private let font = Font.techTitle
    private static let glyphs = Array("abcdefghijklmnopqrstuvwxyz")
    // No stagger and no travel: every letter scrambles in place and settles
    // together. Offsetting by index sends a wave across the code, and moving
    // them at all reads as the line wobbling.
    private static let stagger = 0.0
    private static let fall = 0.45

    private static func revealDuration(_ code: String) -> Double {
        Double(code.count) * stagger + fall
    }

    var body: some View {
        // Frame-rate ticking only while letters are actually scrambling. The
        // drain crawls across the code over ten minutes, so redrawing it twice
        // a second is already smoother than a pixel — and leaving the display
        // link running costs ~20% CPU forever in a menu-bar app that never quits.
        Group {
            if revealStart == nil {
                timeline(.periodic(from: .now, by: 0.5))
            } else {
                timeline(.animation(minimumInterval: 1 / 30))
            }
        }
        .task(id: code) {
            revealStart = .now
            try? await Task.sleep(for: .seconds(Self.revealDuration(code)))
            revealStart = nil
        }
    }

    private func timeline(_ schedule: some TimelineSchedule) -> some View {
        TimelineView(schedule) { context in
            let remaining = max(0, expiresAt.timeIntervalSince(context.date))
            let lifetime = max(1, expiresAt.timeIntervalSince(issuedAt))
            let fraction = min(1, remaining / lifetime)
            let reveal = revealStart.map { context.date.timeIntervalSince($0) }
            ZStack(alignment: .leading) {
                // The ghost would give away the code mid-fall, but it still has
                // to hold the layout, so it hides rather than leaves.
                letters(reveal: nil)
                    .foregroundStyle(.tertiary)
                    .opacity(reveal == nil ? 1 : 0)
                letters(reveal: reveal)
                    .foregroundStyle(Self.tint(fraction))
                    // Ghosts from the left as time is spent, so the drain reads
                    // left to right. Two stops apart give it a soft edge
                    // without measuring the text; a gradient needs no geometry.
                    .mask {
                        let spent = 1 - fraction
                        LinearGradient(
                            stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .clear, location: max(0, spent - 0.12)),
                                .init(color: .black, location: spent),
                                .init(color: .black, location: 1)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
            }
            .help(Self.label(remaining))
        }
    }

    private func letters(reveal: Double?) -> some View {
        HStack(spacing: 0) {
            ForEach(Array(code.enumerated()), id: \.offset) { index, character in
                let progress = reveal
                    .map { min(1, max(0, ($0 - Double(index) * Self.stagger) / Self.fall)) } ?? 1
                // Separators never scramble — holding them still is what makes
                // the three words read as words while they land. They also stay
                // grey through the drain, so the eye reads three words rather
                // than one hyphenated string.
                if character == "-" {
                    Text(String(character)).foregroundStyle(.quaternary)
                } else if progress >= 1 {
                    Text(String(character))
                } else {
                    Text(String(Self.glyphs.randomElement() ?? "x"))
                        .opacity(0.25 + 0.75 * progress)
                }
            }
        }
        .font(font)
    }

    // Ramp toward orange over the last quarter rather than snapping at a
    // threshold, which reads as a glitch when it happens mid-drain.
    private static func tint(_ fraction: Double) -> Color {
        let t = min(1, max(0, (0.25 - fraction) / 0.25))
        guard let blended = NSColor.labelColor.blended(withFraction: t, of: .systemOrange) else {
            return .primary
        }
        return Color(nsColor: blended)
    }

    private static func label(_ remaining: TimeInterval) -> String {
        guard remaining > 0 else { return "Code expired" }
        let total = Int(remaining.rounded())
        return "Expires in \(total / 60):\(String(format: "%02d", total % 60))"
    }
}
