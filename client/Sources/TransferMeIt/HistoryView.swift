import AppKit
import SwiftUI

struct HistoryView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.received.isEmpty {
                Text("Nothing received yet")
                    .font(.techSubheadline)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(model.received) { file in
                            row(file)
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
        }
    }

    private func row(_ file: ReceivedFile) -> some View {
        let exists = file.exists
        return HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .strikethrough(!exists)
                    .foregroundStyle(exists ? .primary : .secondary)
                HStack(spacing: 6) {
                    Text(file.size.formatted(.byteCount(style: .file)))
                    Text(file.receivedAt, format: .relative(presentation: .named))
                }
                .font(.techCaption)
                .foregroundStyle(.secondary)
                if !exists {
                    Text("Moved or deleted")
                        .font(.techCaption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([file.url])
            } label: {
                AkarIcon(name: "Folder", fallback: "folder")
            }
            .buttonStyle(.icon)
            .help("Show in Finder")
            .disabled(!exists)
            Button {
                NSWorkspace.shared.open(file.url)
            } label: {
                AkarIcon(name: "LinkOut", fallback: "arrow.up.forward.app")
            }
            .buttonStyle(.icon)
            .help("Open")
            .disabled(!exists)
        }
    }
}
