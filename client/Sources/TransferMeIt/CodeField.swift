import SwiftUI

// Three boxes, one per word, so the code can be read aloud without anyone
// having to say "dash".
struct CodeField: View {
    @Binding var words: [String]
    @FocusState private var focused: Int?

    // Reads across the three boxes as a sentence, so the empty state explains
    // itself without a label.
    private static let placeholders = ["their", "code", "here"]

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { index in
                TextField(Self.placeholders[index], text: binding(index))
                    .textFieldStyle(.roundedBorder)
                    .font(.techBody)
                    .multilineTextAlignment(.center)
                    .focused($focused, equals: index)
                    .onSubmit { focused = index < 2 ? index + 1 : nil }
            }
        }
    }

    private func binding(_ index: Int) -> Binding<String> {
        Binding(
            get: { words[index] },
            set: { newValue in
                // A pasted whole code arrives in whichever box has focus, so any
                // separator in the incoming text spreads it across all three.
                let parts = newValue
                    .split(whereSeparator: { $0 == "-" || $0 == " " || $0 == "\n" || $0 == "\t" })
                    .map { String($0).lowercased() }
                guard parts.count > 1 else {
                    words[index] = newValue.lowercased()
                    return
                }
                for (offset, part) in parts.prefix(3 - index).enumerated() {
                    words[index + offset] = part
                }
                focused = min(index + parts.count, 2)
            }
        )
    }
}
