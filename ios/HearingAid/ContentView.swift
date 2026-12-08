import SwiftUI

struct ContentView: View {
    @StateObject private var audio = AudioEngine()
    @State private var gainDB: Float = 0
    @State private var trebleDB: Float = 6
    @State private var muted = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        if audio.isRunning {
                            audio.stop()
                        } else {
                            Task { await audio.start() }
                        }
                    } label: {
                        Label(audio.isRunning ? "Stop listening" : "Start listening",
                              systemImage: audio.isRunning ? "stop.circle.fill" : "ear")
                            .font(.headline)
                    }
                    Toggle("Mute", isOn: $muted)
                } footer: {
                    Text("Start with the volume low. Open-fit EarPods can whistle if the gain is high and the earbud is near the microphone.")
                }

                Section("Microphone") {
                    Picker("Input", selection: $audio.selectedInputUID) {
                        ForEach(audio.inputs, id: \.uid) { port in
                            Text(port.portName).tag(Optional(port.uid))
                        }
                    }
                    Text(audio.routeDescription)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }

                Section("Sound") {
                    LabeledSlider(title: "Gain", value: $gainDB, range: -10...30, unit: "dB")
                    LabeledSlider(title: "Treble boost", value: $trebleDB, range: 0...20, unit: "dB")
                }

                Section {
                    LabeledContent("Estimated by iOS") {
                        Text(audio.estimatedLatencyMs.map { String(format: "%.1f ms", $0) } ?? "–")
                    }
                    LabeledContent("Measured") {
                        if audio.isMeasuring {
                            ProgressView()
                        } else {
                            Text(audio.measuredLatencyMs.map { String(format: "%.1f ms", $0) } ?? "–")
                        }
                    }
                    Button("Measure delay") { audio.measureLatency() }
                        .disabled(!audio.isRunning || audio.isMeasuring)
                } header: {
                    Text("Delay")
                } footer: {
                    Text("To measure, hold one EarPod right against the inline microphone, keep the room quiet and tap Measure delay. Under about 30 ms should feel natural.")
                }
            }
            .navigationTitle("Hearing Aid")
            .onChange(of: gainDB) { _, value in audio.settings.gainDB = value }
            .onChange(of: trebleDB) { _, value in audio.settings.trebleDB = value }
            .onChange(of: muted) { _, value in audio.settings.muted = value }
            .alert("Something went wrong", isPresented: Binding(
                get: { audio.errorMessage != nil },
                set: { if !$0 { audio.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(audio.errorMessage ?? "")
            }
        }
    }
}

private struct LabeledSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let unit: String

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%+.0f %@", value, unit))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: 1)
        }
    }
}

#Preview {
    ContentView()
}
