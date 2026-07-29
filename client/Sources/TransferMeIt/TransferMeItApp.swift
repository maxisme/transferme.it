import SwiftUI

@main
struct TransferMeItApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra("Transfer Me It", systemImage: "paperplane.circle.fill") {
            ContentView()
                .environment(model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(model)
        }
    }
}
