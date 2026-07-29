import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    @State private var recipientCode = ""
    @State private var importing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            codeSection
            Divider()
            sendSection
            Divider()
            IncomingList()
            if let banner = model.banner {
                Text(banner)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(width: 360)
    }

    private var codeSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your code")
                .font(.headline)
            if let code = model.code {
                Text(code)
                    .font(.title.monospaced())
                    .textSelection(.enabled)
                if let expiresAt = model.codeExpiresAt {
                    Text(expiresAt, style: .timer)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("No active code")
                    .foregroundStyle(.secondary)
            }
            Button("New code") {
                Task { await model.issueCode() }
            }
        }
    }

    private var sendSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Send a file")
                .font(.headline)
            TextField("their-code-here", text: $recipientCode)
                .textFieldStyle(.roundedBorder)
                .font(.body.monospaced())
            Button {
                importing = true
            } label: {
                Label("Choose file…", systemImage: "doc.badge.plus")
            }
            .disabled(recipientCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || model.sendProgress != nil)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.item]) { result in
                if case .success(let url) = result {
                    startSend(url)
                }
            }
            if model.sendProgress != nil {
                ProgressView()
            }
            if let sas = model.lastSAS {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Verify with recipient")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(sas)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            startSend(url)
            return true
        }
    }

    private func startSend(_ url: URL) {
        let recipient = recipientCode
        Task { await model.send(url: url, to: recipient) }
    }
}
