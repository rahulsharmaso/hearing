import SwiftUI

struct ContentView: View {
    @StateObject private var cleaner = LiveCleaner()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Button {
                if cleaner.isRunning {
                    cleaner.stop()
                } else {
                    cleaner.start()
                }
            } label: {
                Label(cleaner.isRunning ? "Stop listening" : "Start listening",
                      systemImage: cleaner.isRunning ? "stop.circle.fill" : "ear")
                    .font(.title2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(cleaner.isRunning ? .red : .accentColor)
            .keyboardShortcut(.space, modifiers: [])

            Text(cleaner.status)
                .font(.callout)
                .foregroundStyle(.secondary)

            Toggle("Noise cleanup", isOn: $cleaner.cleanupOn)
                .toggleStyle(.switch)
                .help("Turn off to hear the raw microphone and compare.")

            VStack(alignment: .leading) {
                Text("Volume boost: \(Int(cleaner.boostDB)) dB")
                Slider(value: $cleaner.boostDB, in: 0...18, step: 1)
            }

            Divider()

            Picker("Microphone", selection: $cleaner.inputID) {
                ForEach(cleaner.inputs) { device in
                    Text(device.name).tag(Optional(device.id))
                }
            }
            if cleaner.selectedInputIsBluetooth {
                warning("Bluetooth headset mics are call quality and switch the headphones to call mode. Pick the MacBook microphone.")
            }

            Picker("Headphones", selection: $cleaner.outputID) {
                ForEach(cleaner.outputs) { device in
                    Text(device.name).tag(Optional(device.id))
                }
            }
            if cleaner.selectedOutputIsSpeakers {
                warning("Playing through the speakers will feed back into the mic. Use headphones.")
            }

            Picker("Delay", selection: $cleaner.delay) {
                ForEach(LiveCleaner.Delay.allCases) { delay in
                    Text(delay.label).tag(delay)
                }
            }
            .help("Shorter delay keeps voices in sync with lips but can add small gaps. Bluetooth headphones add their own delay on top.")

            Button("Refresh devices") { cleaner.refreshDevices() }
                .buttonStyle(.link)
        }
        .padding(20)
        .frame(width: 380)
        .alert("Something went wrong", isPresented: Binding(
            get: { cleaner.errorMessage != nil },
            set: { if !$0 { cleaner.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(cleaner.errorMessage ?? "")
        }
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.footnote)
            .foregroundStyle(.orange)
    }
}

#Preview {
    ContentView()
}
