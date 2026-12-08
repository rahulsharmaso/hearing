import AVFoundation
import Combine
import CoreAudio
import EfficientNoiseReduction

/// Mic -> 48 kHz -> DeepFilterNet3 -> headphones, using the open-source EfficientNoiseReduction package.
///
/// Based on the package's own `noise-reduction live` command, which Rahul tested on this Mac:
/// adds device selection, conversion to 48 kHz (Bluetooth headphones force 44.1 kHz),
/// an instant on/off for comparison, a volume boost and a delay setting.
final class LiveCleaner: ObservableObject {
    enum Delay: String, CaseIterable, Identifiable {
        case fast, balanced, smooth
        var id: String { rawValue }

        /// DeepFilterNet3 network frames (10 ms each) per call. Bigger chunks use the CPU more
        /// efficiently and leave fewer gaps, but delay the sound.
        var chunkFrames: Int {
            switch self {
            case .fast: return 1
            case .balanced: return 10
            case .smooth: return 47 // the 0.5 s setting tested on 2026-12-08
            }
        }

        var label: String {
            switch self {
            case .fast: return "Fast (about 0.07 s)"
            case .balanced: return "Balanced (about 0.16 s)"
            case .smooth: return "Smooth (about 0.5 s)"
            }
        }
    }

    /// Values read by the audio thread. Plain stores are fine for this prototype.
    final class Controls {
        var cleanupOn = true
        var gain: Float = 1
    }

    @Published private(set) var isRunning = false
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var outputs: [AudioDevice] = []
    @Published var inputID: AudioDeviceID? { didSet { restartIfRunning(oldValue != inputID) } }
    @Published var outputID: AudioDeviceID? { didSet { restartIfRunning(oldValue != outputID) } }
    @Published var delay: Delay = .smooth { didSet { restartIfRunning(oldValue != delay) } }
    @Published var cleanupOn = true { didSet { controls.cleanupOn = cleanupOn } }
    @Published var boostDB: Double = 0 { didSet { controls.gain = Float(pow(10, boostDB / 20)) } }
    @Published private(set) var status = "Stopped"
    @Published var errorMessage: String?

    private let controls = Controls()
    private var engine: AVAudioEngine?
    private var enhancer: RealtimeEnhancer?
    private var model: DeepFilterNet3?
    private var statusTimer: Timer?

    private static let modelRate = Double(DeepFilterNet3.sampleRate)

    init() {
        refreshDevices()
    }

    // MARK: - Devices

    func refreshDevices() {
        inputs = AudioDevices.list(input: true)
        outputs = AudioDevices.list(input: false)
        if inputID == nil || !inputs.contains(where: { $0.id == inputID }) {
            // Prefer the Mac's own microphone: a Bluetooth headset mic drops to call quality.
            inputID = inputs.first(where: \.isBuiltIn)?.id ?? AudioDevices.defaultDevice(input: true)
        }
        if outputID == nil || !outputs.contains(where: { $0.id == outputID }) {
            // Prefer headphones (anything that is not the built-in speakers) to avoid feedback.
            outputID = outputs.first(where: { !$0.isBuiltIn })?.id ?? AudioDevices.defaultDevice(input: false)
        }
    }

    var selectedInputIsBluetooth: Bool {
        inputs.first(where: { $0.id == inputID })?.isBluetooth ?? false
    }

    var selectedOutputIsSpeakers: Bool {
        outputs.first(where: { $0.id == outputID })?.isBuiltIn ?? false
    }

    // MARK: - Start and stop

    func start() {
        guard !isRunning else { return }
        errorMessage = nil
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            startEngine()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    if granted {
                        self.startEngine()
                    } else {
                        self.errorMessage = "Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone."
                    }
                }
            }
        default:
            errorMessage = "Microphone access is off. Turn it on in System Settings > Privacy & Security > Microphone."
        }
    }

    func stop() {
        statusTimer?.invalidate()
        statusTimer = nil
        engine?.stop()
        engine = nil
        enhancer?.stop()
        enhancer = nil
        isRunning = false
        status = "Stopped"
    }

    private func restartIfRunning(_ changed: Bool) {
        guard changed, isRunning else { return }
        stop()
        startEngine()
    }

    private func startEngine() {
        do {
            try buildAndStart()
            isRunning = true
            startStatusTimer()
        } catch {
            stop()
            errorMessage = error.localizedDescription
        }
    }

    private func buildAndStart() throws {
        if model == nil {
            model = try DeepFilterNet3()
        }
        guard let model else { return }

        let engine = AVAudioEngine()
        if let inputID { try Self.setDevice(inputID, on: engine.inputNode) }
        if let outputID { try Self.setDevice(outputID, on: engine.outputNode) }

        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw NSError(domain: "HearingAid", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The selected microphone is not available.",
            ])
        }
        guard let monoInput = AVAudioFormat(standardFormatWithSampleRate: inputFormat.sampleRate, channels: 1),
              let modelFormat = AVAudioFormat(standardFormatWithSampleRate: Self.modelRate, channels: 1),
              let converter = AVAudioConverter(from: monoInput, to: modelFormat) else {
            throw NSError(domain: "HearingAid", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Could not set up audio conversion to 48 kHz.",
            ])
        }

        let enhancer = RealtimeEnhancer(DeepFilterNet3Enhancer(model: model, chunkFrames: delay.chunkFrames))
        let bypass = RingBuffer(capacity: Int(Self.modelRate))
        let controls = self.controls

        // Capture side: mix to mono, convert to 48 kHz, feed both the enhancer and the bypass path.
        // The tap runs on an AVAudioEngine worker thread, not the real-time thread, so converting here is fine.
        let channels = Int(inputFormat.channelCount)
        let tapFrames = AVAudioFrameCount(inputFormat.sampleRate / 100)
        let maxIn: AVAudioFrameCount = 1 << 15
        guard let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoInput, frameCapacity: maxIn),
              let convertedBuffer = AVAudioPCMBuffer(
                pcmFormat: modelFormat,
                frameCapacity: AVAudioFrameCount(Double(maxIn) * Self.modelRate / inputFormat.sampleRate) + 64) else {
            throw NSError(domain: "HearingAid", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Could not allocate audio buffers.",
            ])
        }

        engine.inputNode.installTap(onBus: 0, bufferSize: tapFrames, format: inputFormat) { buffer, _ in
            guard let source = buffer.floatChannelData, let mono = monoBuffer.floatChannelData?[0] else { return }
            let n = min(Int(buffer.frameLength), Int(maxIn))
            for i in 0..<n {
                var sum: Float = 0
                for c in 0..<channels { sum += source[c][i] }
                mono[i] = sum / Float(channels)
            }
            monoBuffer.frameLength = AVAudioFrameCount(n)

            convertedBuffer.frameLength = 0
            var supplied = false
            var conversionError: NSError?
            _ = converter.convert(to: convertedBuffer, error: &conversionError) { _, inputStatus in
                if supplied {
                    // Keep the converter's filter state between callbacks.
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                inputStatus.pointee = .haveData
                return monoBuffer
            }
            guard conversionError == nil, let out = convertedBuffer.floatChannelData?[0] else { return }
            let count = Int(convertedBuffer.frameLength)
            enhancer.write(UnsafeBufferPointer(start: out, count: count))
            bypass.write(out, count: count)
        }

        // Playback side: cleaned speech (or the raw mic when cleanup is off), with the volume boost.
        let source = AVAudioSourceNode(format: modelFormat) { _, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard let data = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            let n = Int(frameCount)
            if controls.cleanupOn {
                enhancer.read(into: UnsafeMutableBufferPointer(start: data, count: n))
            } else {
                bypass.discardOldest(keeping: n * 2)
                bypass.read(into: data, count: n)
            }
            let gain = controls.gain
            for i in 0..<n {
                data[i] = max(-1, min(1, data[i] * gain))
            }
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: modelFormat)

        engine.prepare()
        try engine.start()
        self.engine = engine
        self.enhancer = enhancer
    }

    private static func setDevice(_ id: AudioDeviceID, on node: AVAudioIONode) throws {
        guard let unit = node.audioUnit else { return }
        var device = id
        let status = AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &device, UInt32(MemoryLayout<AudioDeviceID>.size))
        if status != noErr {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Could not switch to the selected audio device (error \(status)).",
            ])
        }
    }

    private func startStatusTimer() {
        statusTimer?.invalidate()
        statusTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, let enhancer = self.enhancer else { return }
            let ms = Int((enhancer.latencySeconds * 1_000).rounded())
            self.status = "Listening · cleanup delay \(ms) ms · gaps \(enhancer.underruns)"
        }
        statusTimer?.fire()
    }
}
