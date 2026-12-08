import AVFoundation
import Combine
import EfficientNoiseReduction

/// Runs the live loop: microphone -> processing -> earphones, with as little delay as iOS allows.
///
/// Audio path: input node -> sink node (processing) -> ring buffer -> source node -> main mixer -> output.
/// The render blocks capture only the objects they need, never `self`, so nothing on the audio thread
/// touches SwiftUI state.
final class AudioEngine: ObservableObject {
    enum EngineError: LocalizedError {
        case noInput
        case badFormat

        var errorDescription: String? {
            switch self {
            case .noInput: return "No microphone is available. Plug in the EarPods and try again."
            case .badFormat: return "The microphone reported an audio format the app cannot use."
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var inputs: [AVAudioSessionPortDescription] = []
    @Published var selectedInputUID: String? {
        didSet { applyPreferredInput() }
    }
    @Published private(set) var routeDescription = "Not started"
    @Published private(set) var estimatedLatencyMs: Double?
    @Published private(set) var measuredLatencyMs: Double?
    @Published private(set) var isMeasuring = false
    @Published var errorMessage: String?
    /// Apple's built-in voice processing: noise suppression plus echo cancellation, the same
    /// processing FaceTime uses. Adds some delay. Also unlocks Mic Mode (Voice Isolation) in Control Center.
    @Published private(set) var noiseReductionEnabled = false
    /// DeepFilterNet3 speech enhancement from the open-source EfficientNoiseReduction package.
    @Published private(set) var speechCleanupEnabled = true
    /// Bluetooth headphones: false = play through them in high quality (A2DP) and listen with the
    /// iPhone mic; true = use the headphones' own mic (call-quality HFP, 16 kHz, so no AI cleanup).
    @Published private(set) var bluetoothMicEnabled = false
    /// Why speech cleanup is not running, if it was asked for but could not start.
    @Published private(set) var speechCleanupProblem: String?

    let settings = ProcessingSettings()

    private let engine = AVAudioEngine()
    private let processor: AudioProcessor
    private let meter = LatencyMeter()
    private let ring = RingBuffer(capacity: 48_000)
    private let scratchCapacity = 8_192
    private let scratch: UnsafeMutablePointer<Float>
    private var sinkNode: AVAudioSinkNode?
    private var sourceNode: AVAudioSourceNode?
    private var observers: [NSObjectProtocol] = []
    private var deepFilterModel: DeepFilterNet3?
    private var enhancer: RealtimeEnhancer?

    /// Ask iOS for 5 ms I/O buffers. It may round this to the nearest size the hardware supports.
    private let preferredBufferDuration: TimeInterval = 0.005

    init() {
        processor = SpeechProcessor(settings: settings)
        scratch = .allocate(capacity: scratchCapacity)
        scratch.initialize(repeating: 0, count: scratchCapacity)

        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.refreshRoute()
        })
        observers.append(center.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            self?.restartAfterConfigurationChange()
        })
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
        scratch.deallocate()
    }

    // MARK: - Controls

    @MainActor
    func start() async {
        guard !isRunning else { return }
        errorMessage = nil
        let granted = await AVAudioApplication.requestRecordPermission()
        guard granted else {
            errorMessage = "Microphone access is off. Turn it on in Settings > Privacy & Security > Microphone."
            return
        }
        do {
            try configureSession()
            refreshRoute()
            try startEngine()
            isRunning = true
            refreshRoute()
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    @MainActor
    func stop() {
        engine.stop()
        teardownNodes()
        enhancer?.stop()
        enhancer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        isRunning = false
        isMeasuring = false
        estimatedLatencyMs = nil
    }

    /// Plays a short beep and times how long the microphone takes to hear it.
    @MainActor
    func measureLatency() {
        guard isRunning, !isMeasuring else { return }
        guard !noiseReductionEnabled else {
            // Echo cancellation removes the beep before the app can hear it.
            errorMessage = "Turn off Apple noise reduction to measure the delay. Its echo cancellation removes the test beep."
            return
        }
        isMeasuring = true
        measuredLatencyMs = nil
        let session = AVAudioSession.sharedInstance()
        // The live path adds about one I/O buffer (ring buffer hop) and the processor's own delay
        // on top of the hardware loop that the beep measures.
        let softwareDelay = session.ioBufferDuration + processor.latency + (enhancer?.latencySeconds ?? 0)
        meter.onResult = { [weak self] seconds in
            guard let self else { return }
            self.isMeasuring = false
            if let seconds {
                self.measuredLatencyMs = (seconds + softwareDelay) * 1_000
            } else {
                self.errorMessage = "The beep was not heard. Hold one EarPod right next to the inline microphone and try again."
            }
        }
        meter.requestMeasurement()
    }

    @MainActor
    func setNoiseReduction(_ enabled: Bool) {
        guard enabled != noiseReductionEnabled else { return }
        noiseReductionEnabled = enabled
        guard isRunning else { return }
        engine.stop()
        do {
            try configureSession()
            try startEngine()
            refreshRoute()
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    @MainActor
    func setSpeechCleanup(_ enabled: Bool) {
        guard enabled != speechCleanupEnabled else { return }
        speechCleanupEnabled = enabled
        guard isRunning else { return }
        engine.stop()
        do {
            try startEngine()
            refreshRoute()
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    @MainActor
    func setBluetoothMic(_ enabled: Bool) {
        guard enabled != bluetoothMicEnabled else { return }
        bluetoothMicEnabled = enabled
        selectedInputUID = nil
        guard isRunning else { return }
        engine.stop()
        do {
            try configureSession()
            refreshRoute()
            try startEngine()
            refreshRoute()
        } catch {
            errorMessage = error.localizedDescription
            stop()
        }
    }

    /// Opens Apple's Mic Mode picker (Standard, Voice Isolation, Wide Spectrum).
    /// Only offered while voice processing is on and the app is using the microphone.
    @MainActor
    func showMicModePicker() {
        AVCaptureDevice.showSystemUserInterface(.microphoneModes)
    }

    // MARK: - Session and route

    private func configureSession() throws {
        let session = AVAudioSession.sharedInstance()
        // Measurement mode turns off Apple's voice processing and automatic gain, which add delay
        // and change the sound. Output goes to the wired earphones when they are plugged in.
        // With noise reduction on, voice chat mode lets Apple's voice processing do its work.
        try session.setCategory(.playAndRecord,
                                mode: noiseReductionEnabled ? .voiceChat : .measurement,
                                options: bluetoothMicEnabled ? [.allowBluetooth] : [.allowBluetoothA2DP])
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(preferredBufferDuration)
        try session.setActive(true)
        applyPreferredInput()
    }

    private func applyPreferredInput() {
        let session = AVAudioSession.sharedInstance()
        guard let uid = selectedInputUID,
              let port = session.availableInputs?.first(where: { $0.uid == uid }) else { return }
        if session.preferredInput?.uid != uid {
            do {
                try session.setPreferredInput(port)
            } catch {
                errorMessage = "Could not switch microphone: \(error.localizedDescription)"
            }
        }
    }

    private func refreshRoute() {
        let session = AVAudioSession.sharedInstance()
        inputs = session.availableInputs ?? []
        let route = session.currentRoute
        if selectedInputUID == nil || !inputs.contains(where: { $0.uid == selectedInputUID }) {
            // Prefer a wired headset mic (EarPods) when one is plugged in.
            let preferred = inputs.first(where: { port in
                port.portType == .headsetMic || port.portType == .usbAudio
                    || (bluetoothMicEnabled && port.portType == .bluetoothHFP)
            }) ?? route.inputs.first
            selectedInputUID = preferred?.uid
        }
        let input = route.inputs.map(\.portName).joined(separator: ", ")
        let output = route.outputs.map(\.portName).joined(separator: ", ")
        routeDescription = "In: \(input.isEmpty ? "none" : input)  Out: \(output.isEmpty ? "none" : output)"

        if isRunning {
            let seconds = session.inputLatency + session.outputLatency
                + session.ioBufferDuration * 2 + processor.latency + (enhancer?.latencySeconds ?? 0)
            estimatedLatencyMs = seconds * 1_000
        }
    }

    // MARK: - Engine

    private func startEngine() throws {
        teardownNodes()

        let input = engine.inputNode
        // Must be set while the engine is stopped, before reading the input format,
        // because voice processing can change the format.
        if input.isVoiceProcessingEnabled != noiseReductionEnabled {
            try input.setVoiceProcessingEnabled(noiseReductionEnabled)
        }
        if noiseReductionEnabled {
            // Automatic gain would raise background noise in quiet gaps; the app has its own gain.
            input.isVoiceProcessingAGCEnabled = false
        }
        let hardwareFormat = input.inputFormat(forBus: 0)
        guard hardwareFormat.sampleRate > 0, hardwareFormat.channelCount > 0 else {
            throw EngineError.noInput
        }
        let sampleRate = hardwareFormat.sampleRate
        guard let inputFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                                              channels: hardwareFormat.channelCount),
              let monoFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            throw EngineError.badFormat
        }

        enhancer?.stop()
        enhancer = nil
        speechCleanupProblem = nil
        if speechCleanupEnabled {
            if Int(sampleRate) == DeepFilterNet3.sampleRate {
                if deepFilterModel == nil {
                    deepFilterModel = try DeepFilterNet3()
                }
                if let model = deepFilterModel {
                    // Runs the network on its own thread; the audio callbacks only copy samples.
                    enhancer = RealtimeEnhancer(DeepFilterNet3Enhancer(model: model, chunkFrames: 1))
                }
            } else {
                speechCleanupProblem = "Speech cleanup needs 48 kHz audio, but this microphone runs at \(Int(sampleRate)) Hz."
            }
        }

        processor.prepare(sampleRate: sampleRate)
        meter.reset(sampleRate: sampleRate)
        ring.reset()

        let ioFrames = max(64, Int((AVAudioSession.sharedInstance().ioBufferDuration * sampleRate).rounded()))
        // Never let more than two buffers of audio wait in the ring, so delay cannot creep up.
        let maxBufferedFrames = ioFrames * 2

        let ring = self.ring
        let processor = self.processor
        let meter = self.meter
        let settings = self.settings
        let scratch = self.scratch
        let scratchCapacity = self.scratchCapacity
        let enhancer = self.enhancer

        // Input side: uses the first channel only (the EarPods and iPhone mics are mono).
        let sink = AVAudioSinkNode { _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: bufferList))
            guard let data = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let total = Int(frameCount)
            meter.analyzeInput(data, count: total)
            if let enhancer {
                // DeepFilterNet path: hand raw audio to the enhancer; the output side reads it back.
                enhancer.write(UnsafeBufferPointer(start: data, count: total))
                return noErr
            }
            var offset = 0
            while offset < total {
                let n = min(scratchCapacity, total - offset)
                scratch.update(from: data + offset, count: n)
                processor.process(scratch, count: n)
                ring.write(scratch, count: n)
                offset += n
            }
            return noErr
        }

        // Output side: plays the processed audio, or the latency beep while measuring.
        let source = AVAudioSourceNode(format: monoFormat) { _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let out = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frameCount)
            if meter.renderOutput(out, count: n) {
                ring.reset()
            } else if settings.muted {
                out.update(repeating: 0, count: n)
                ring.reset()
            } else if let enhancer {
                enhancer.read(into: UnsafeMutableBufferPointer(start: out, count: n))
                processor.process(out, count: n)
            } else {
                ring.discardOldest(keeping: maxBufferedFrames)
                ring.read(into: out, count: n)
            }
            for i in 1..<max(1, buffers.count) {
                buffers[i].mData?.assumingMemoryBound(to: Float.self).update(from: out, count: n)
            }
            return noErr
        }

        engine.attach(sink)
        engine.attach(source)
        engine.connect(input, to: sink, format: inputFormat)
        engine.connect(source, to: engine.mainMixerNode, format: monoFormat)
        sinkNode = sink
        sourceNode = source

        engine.prepare()
        try engine.start()
    }

    private func teardownNodes() {
        if let sinkNode {
            engine.detach(sinkNode)
        }
        if let sourceNode {
            engine.detach(sourceNode)
        }
        sinkNode = nil
        sourceNode = nil
    }

    /// iOS stops the engine when the hardware changes, for example when EarPods are plugged in or out.
    private func restartAfterConfigurationChange() {
        guard isRunning else { return }
        do {
            try startEngine()
            refreshRoute()
        } catch {
            errorMessage = error.localizedDescription
            Task { @MainActor in self.stop() }
        }
    }
}
