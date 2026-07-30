import SwiftUI
import TransferKit

struct IncomingList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Incoming")
                .font(.headline)
            if model.inbox.isEmpty {
                ContentUnavailableView("No incoming transfers", systemImage: "tray")
            } else {
                ForEach(model.inbox, id: \.transferID) { item in
                    row(item)
                }
            }
        }
    }

    private func row(_ item: InboxItem) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.ciphertextSize.formatted(.byteCount(style: .file)))
                Text(item.createdAt, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Safety words: \(item.sas)")
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
            Spacer()
            Button("Decline") {
                Task { await model.decline(item) }
            }
            .buttonStyle(.bordered)
            Button("Accept") {
                Task { await model.accept(item) }
            }
            .buttonStyle(.borderedProminent)
        }
    }
}
