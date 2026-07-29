import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section("Server") {
                TextField("Server URL", text: $model.serverURL)
            }
            Section("Device") {
                if let deviceID = model.deviceID {
                    Text(deviceID)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                } else {
                    Text("Not registered")
                        .foregroundStyle(.secondary)
                }
                Button("Reset device", role: .destructive) {
                    model.resetDevice()
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 380, height: 220)
    }
}
