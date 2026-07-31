import AppKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAdvanced = false

    var body: some View {
        @Bindable var model = model
        VStack(alignment: .leading, spacing: 14) {
            section("Saving incoming files") {
                HStack(spacing: 6) {
                    AkarIcon(name: "Folder", fallback: "folder", size: 14)
                    Text(model.downloadDirectory.lastPathComponent)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button(model.saveLocation == nil ? "Choose…" : "Clear") {
                        model.saveLocation == nil ? chooseLocation() : (model.saveLocation = nil)
                    }
                }
                Toggle("Download new files automatically", isOn: $model.autoDownload)
                    .disabled(model.saveLocation == nil)
                if model.saveLocation == nil {
                    Text("Pick a folder first — there's nowhere to put them otherwise.")
                        .font(.techCaption)
                        .foregroundStyle(.secondary)
                }
            }

            Divider()

            section("General") {
                Toggle("Start Transfer Me It at login", isOn: $model.launchAtLogin)
                Button {
                    NSWorkspace.shared.open(URL(string: "https://transferme.it")!)
                } label: {
                    HStack(spacing: 4) {
                        AkarIcon(name: "LinkOut", fallback: "arrow.up.forward.square", size: 13)
                        Text("Open transferme.it")
                    }
                }
                .buttonStyle(.link)
            }

            Divider()

            DisclosureGroup("Advanced", isExpanded: $showingAdvanced) {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("Server URL", text: $model.serverURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.techCaption)
                    if let deviceID = model.deviceID {
                        Text(deviceID)
                            .font(.techCaption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    Button("Reset device", role: .destructive) {
                        model.resetDevice()
                    }
                }
                .padding(.top, 6)
            }
            .font(.techSubheadline)
        }
    }

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.techHeadline)
            content()
        }
    }

    private func chooseLocation() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.saveLocation = url.path
    }
}
