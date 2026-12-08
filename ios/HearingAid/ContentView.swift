import SwiftUI

struct ContentView: View {
    @StateObject private var audio = AudioEngine()
    @State private var gainDB: Float = 0
    @State private var trebleDB: Float = 6
    @State private var muted = false
    @State private var lowCut = true
    @State private var noiseReduction = false
    @State private var speechCleanup = true
    @State private var bluetoothMic = false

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

                Section {
                    Toggle("Use the headphones' own mic", isOn: $bluetoothMic)
                } header: {
                    Text("Bluetooth headphones")
                } footer: {
                    Text("Off (recommended): sound plays through the headphones in full quality and the iPhone mic listens, so put the phone near the person talking. On: the headphones' mic is used instead, but iOS switches them to call quality and AI speech cleanup cannot run. Bluetooth adds about 150 to 250 ms of delay either way.")
                }

                Section {
                    Toggle("AI speech cleanup (DeepFilterNet)", isOn: $speechCleanup)
                    if let problem = audio.speechCleanupProblem {
                        Text(problem)
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                    Toggle("Apple noise reduction", isOn: $noiseReduction)
                    Toggle("Cut fan and hum rumble", isOn: $lowCut)
                    if audio.noiseReductionEnabled && audio.isRunning {
                        Button("Mic Mode (try Voice Isolation)") { audio.showMicModePicker() }
                    }
                } header: {
                    Text("Noise")
                } footer: {
                    Text("AI speech cleanup removes background noise with the open-source DeepFilterNet3 model and adds about 70 ms of delay. Apple noise reduction is the processing FaceTime uses and adds a little delay. Voice Isolation is stronger but keeps the voice closest to the mic, so place the iPhone facing the person you're listening to.")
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
            .onChange(of: lowCut) { _, value in audio.settings.lowCutEnabled = value }
            .onChange(of: noiseReduction) { _, value in audio.setNoiseReduction(value) }
            .onChange(of: speechCleanup) { _, value in audio.setSpeechCleanup(value) }
            .onChange(of: bluetoothMic) { _, value in audio.setBluetoothMic(value) }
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
