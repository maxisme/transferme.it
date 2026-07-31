import SwiftUI
import TransferKit

struct IncomingList: View {
    @Environment(AppModel.self) private var model
    let items: [InboxItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Incoming")
                .font(.techHeadline)
            ForEach(items, id: \.transferID) { item in
                row(item)
            }
        }
    }

    private func row(_ item: InboxItem) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(model.offerNames[item.transferID] ?? "File")
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(item.ciphertextSize.formatted(.byteCount(style: .file)))
                    .font(.techCaption)
                    .foregroundStyle(.secondary)
                Text(item.createdAt, format: .relative(presentation: .named))
                    .font(.techCaption)
                    .foregroundStyle(.secondary)
                Text("Safety words: \(item.sas)")
                    .font(.techCaption)
                    .textSelection(.enabled)
            }
            Spacer()
            Button {
                Task { await model.decline(item) }
            } label: {
                AkarIcon(name: "Cross", fallback: "xmark", size: 13)
            }
            .buttonStyle(.bordered)
            .help("Decline")
            Button {
                Task { await model.accept(item) }
            } label: {
                AkarIcon(name: "Check", fallback: "checkmark", size: 13)
            }
            .buttonStyle(.borderedProminent)
            .help("Accept")
        }
    }
}
