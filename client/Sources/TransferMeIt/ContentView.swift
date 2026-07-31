import AppKit
import SwiftUI
import TransferKit
import UniformTypeIdentifiers

struct ContentView: View {
    enum Page { case main, history, settings }

    @Environment(AppModel.self) private var model
    @State private var recipientWords = ["", "", ""]
    @State private var page = Page.main

    private var recipientCode: String {
        let words = recipientWords.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return words.contains(where: \.isEmpty) ? "" : words.joined(separator: "-")
    }

    private var offers: [InboxItem] {
        model.inbox.sorted { $0.createdAt > $1.createdAt }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            toolbar
            switch page {
            case .main: mainPanel
            case .history: HistoryView()
            case .settings: SettingsView()
            }
            if let progress = model.sendProgress {
                progressRow("Uploading", progress)
            }
            if let progress = model.receiveProgress {
                progressRow(model.receiveStatus ?? "Downloading", progress)
            }
            if let banner = model.banner {
                Text(banner)
                    .font(.techFootnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(width: 360)
        .font(.techBody)
    }

    private var toolbar: some View {
        HStack(spacing: 6) {
            switch page {
            case .main:
                EmptyView()
            case .history, .settings:
                Button {
                    page = .main
                } label: {
                    AkarIcon(name: "ChevronLeft", fallback: "chevron.left")
                }
                .buttonStyle(.icon)
                Text(page == .history ? "Received files" : "Settings")
                    .font(.techHeadline)
            }
            Spacer()
            if page != .history {
                Button {
                    page = .history
                } label: {
                    AkarIcon(name: "File", fallback: "doc.on.doc")
                }
                .buttonStyle(.icon)
                .help("Received files")
            }
            if page != .settings {
                Button {
                    page = .settings
                } label: {
                    AkarIcon(name: "Gear", fallback: "gearshape")
                }
                .buttonStyle(.icon)
                .help("Settings")
            }
        }
    }

    @ViewBuilder
    private var mainPanel: some View {
        let offers = offers
        let rest = Array(offers.dropFirst())
        if let offer = offers.first {
            offerSection(offer)
        }
        codeCard
        sendSection
        if !rest.isEmpty {
            Divider()
            IncomingList(items: rest)
        }
    }

    private func progressRow(_ label: String, _ progress: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(label)
                Spacer()
                Text(progress.formatted(.percent.precision(.fractionLength(0))))
                    .monospacedDigit()
            }
            .font(.techFootnote)
            .foregroundStyle(.secondary)
            ProgressView(value: progress)
        }
    }

    private func offerSection(_ item: InboxItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Incoming file")
                .font(.techHeadline)
            Text(model.offerNames[item.transferID] ?? "File")
                .font(.techBodyStrong)
                .lineLimit(2)
                .truncationMode(.middle)
            Text(item.ciphertextSize.formatted(.byteCount(style: .file)))
                .font(.techSubheadline)
                .foregroundStyle(.secondary)
            Text("Check these match the sender")
                .font(.techCaption)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                Text(item.sas)
                    .font(.techBody)
                    .textSelection(.enabled)
                CopyButton(value: item.sas)
            }
            HStack {
                Button {
                    Task { await model.decline(item) }
                } label: {
                    HStack(spacing: 4) {
                        AkarIcon(name: "Cross", fallback: "xmark", size: 13)
                        Text("Decline")
                    }
                }
                .buttonStyle(.bordered)
                Button {
                    Task { await model.accept(item) }
                } label: {
                    HStack(spacing: 4) {
                        AkarIcon(name: "Check", fallback: "checkmark", size: 13)
                        Text("Accept")
                    }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var codeCard: some View {
        VStack(spacing: 8) {
            if let code = model.code {
                if let issuedAt = model.codeIssuedAt, let expiresAt = model.codeExpiresAt {
                    CodeCountdown(code: code, issuedAt: issuedAt, expiresAt: expiresAt)
                } else {
                    Text(code)
                        .font(.techTitle)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                HStack(spacing: 4) {
                    CopyButton(value: code)
                    newCodeButton
                }
            } else {
                Text("No active code")
                    .font(.techTitle)
                    .foregroundStyle(.secondary)
                newCodeButton
            }
        }
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(.quaternary, lineWidth: 1)
        }
    }

    private var newCodeButton: some View {
        Button {
            Task { await model.issueCode() }
        } label: {
            AkarIcon(name: "ArrowCycle", fallback: "arrow.triangle.2.circlepath", size: 14)
        }
        .buttonStyle(.icon)
        .help("New code")
    }

    private var sendSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Send a file")
                .font(.techHeadline)
                .frame(maxWidth: .infinity, alignment: .center)
            CodeField(words: $recipientWords)
            if let staged = model.stagedFile {
                stagedFileRow(staged)
            }
            Button {
                if let staged = model.stagedFile {
                    startSend(staged)
                } else {
                    chooseFile()
                }
            } label: {
                HStack(spacing: 6) {
                    AkarIcon(name: "Send", fallback: "paperplane", size: 13)
                    Text(model.stagedFile == nil ? "Choose file…" : "Send")
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 3)
            }
            .buttonStyle(.borderedProminent)
            .disabled(recipientCode.isEmpty || model.sendProgress != nil)
            .padding(.top, 4)
            if let sas = model.lastSAS {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Verify with recipient")
                        .font(.techCaption)
                        .foregroundStyle(.secondary)
                    Text(sas)
                        .font(.techBody)
                        .textSelection(.enabled)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first else { return false }
            model.stagedFile = url
            return true
        }
    }

    private func stagedFileRow(_ url: URL) -> some View {
        HStack(spacing: 6) {
            AkarIcon(name: "File", fallback: "doc", size: 13)
            VStack(alignment: .leading, spacing: 1) {
                Text(url.lastPathComponent)
                    .font(.techBodyStrong)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(url.deletingLastPathComponent().path)
                    .font(.techCaption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer()
            Button {
                model.stagedFile = nil
            } label: {
                AkarIcon(name: "Cross", fallback: "xmark", size: 12)
            }
            .buttonStyle(.icon)
            .help("Remove")
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
        .help(url.path)
    }

    // NSOpenPanel rather than .fileImporter purely so the confirm button can say
    // "Send" — SwiftUI gives no way to relabel it.
    private func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Send"
        panel.message = "Choose a file to send to \(recipientCode)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        startSend(url)
    }

    private func startSend(_ url: URL) {
        let recipient = recipientCode
        Task {
            await model.send(url: url, to: recipient)
            model.stagedFile = nil
        }
    }
}

struct CopyButton: View {
    let value: String
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(value, forType: .string)
            copied = true
        } label: {
            AkarIcon(name: "Copy", fallback: "doc.on.doc", size: 14)
        }
        .buttonStyle(copied ? .icon(tint: .green) : .icon)
        .help(copied ? "Copied" : "Copy")
        // The colour is a claim about what is on the clipboard, so it only
        // stops being true when the thing it copied changes.
        .onChange(of: value) { copied = false }
    }
}
