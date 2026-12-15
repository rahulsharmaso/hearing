import SwiftUI

@main
struct HearingAidMacApp: App {
    var body: some Scene {
        WindowGroup("Hearing Aid") {
            ContentView()
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)

        // Command-comma. Only needed for Claude summaries on Macs without Apple Intelligence.
        Settings {
            SettingsView()
                .preferredColorScheme(.dark)
        }
    }
}

private struct SettingsView: View {
    @State private var key = Keychain.apiKey ?? ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Anthropic API key")
                .font(Theme.sans(12))
                .foregroundStyle(Theme.muted)
            SecureField("", text: $key)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
                .onChange(of: key) { _, _ in save() }
        }
        .padding(20)
        .frame(width: 360)
        .background(Theme.canvas)
    }

    private func save() {
        Keychain.apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
