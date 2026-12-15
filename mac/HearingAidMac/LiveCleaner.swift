import AVFoundation
import Combine
import CoreAudio
import EfficientNoiseReduction

/// Mic -> 48 kHz -> DeepFilterNet3 -> HACore (volume limit, Boost, replay memory) -> headphones,
/// using the open-source EfficientNoiseReduction package for the noise removal.
///
/// Based on the package's own `noise-reduction live` command, which Rahul tested on this Mac:
/// adds device selection, conversion to 48 kHz (Bluetooth headphones force 44.1 kHz),
/// an instant on/off for comparison, a volume boost and an automatic delay step-up.
final class LiveCleaner: ObservableObject {
    /// Chunk sizes tried in order: start with the lowest delay, step up only if the sound breaks up.
    enum Delay: Int, CaseIterable, Comparable {
        case fast, balanced, smooth
        static func < (a: Delay, b: Delay) -> Bool { a.rawValue < b.rawValue }
        var next: Delay? { Delay(rawValue: rawValue + 1) }

        /// DeepFilterNet3 network frames (10 ms each) per call. Bigger chunks use the CPU more
        /// efficiently and leave fewer gaps, but delay the sound.
        var chunkFrames: Int {
            switch self {
            case .fast: return 1
            case .balanced: return 10
            case .smooth: return 47 // the 0.5 s setting tested on 2026-12-08
            }
        }
    }

    /// Values read by the audio thread. Plain stores are fine for this prototype.
    final class Controls {
        var cleanupOn = true
    }

    /// Preallocated memory for the audio thread, which must not allocate.
    final class Scratch {
        static let capacity = 4_096
        let voice = UnsafeMutablePointer<Float>.allocate(capacity: Scratch.capacity)
        deinit { voice.deallocate() }
    }

    /// Live sound level while a spoken answer plays (about -12 dB).
    static let voiceDuck: Float = 0.25

    /// Peak RMS levels written by the audio callbacks and drained by the UI at 30 Hz.
    final class Meters {
        var input: Float = 0
        var output: Float = 0
    }

    /// Number of bars in the radial voice visual.
    static let historyLength = 72

    @Published private(set) var isRunning = false
    @Published private(set) var inputs: [AudioDevice] = []
    @Published private(set) var outputs: [AudioDevice] = []
    @Published var inputID: AudioDeviceID? { didSet { restartIfRunning(oldValue != inputID) } }
    @Published var outputID: AudioDeviceID? { didSet { restartIfRunning(oldValue != outputID) } }
    @Published var cleanupOn = true { didSet { controls.cleanupOn = cleanupOn } }
    @Published var boostDB: Double = 0 { didSet { hearing?.setBoost(boostDB) } }
    @Published private(set) var status = "Stopped"
    /// Room loudness at the input, 0...1.
    @Published private(set) var inputLevel: Float = 0
    /// Recent output (voice) levels, 0...1, oldest first.
    @Published private(set) var voiceHistory = [Float](repeating: 0, count: LiveCleaner.historyLength)
    /// Current cleanup delay in milliseconds while listening.
    @Published private(set) var delayMs: Int?
    @Published var errorMessage: String?

    let assistant = Assistant()

    private let controls = Controls()
    private let meters = Meters()
    private let scratch = Scratch()
    /// The shared engine. Kept across restarts so Replay still has the last 40 seconds.
    private var hearing: HearingEngine?
    private var assistantChanges: AnyCancellable?
    private var meterTimer: Timer?
    private var capture: MicCapture?
    private var engine: AVAudioEngine?
    /// Current chunk size; only ever steps up, and stays there for the rest of the session.
    private var delay: Delay = .fast
    /// Underrun counts from the last few status ticks (one per second), oldest first.
    private var underrunHistory: [Int] = []
    private var enhancer: RealtimeEnhancer?
    private var model: DeepFilterNet3?
    private var statusTimer: Timer?

    private static let modelRate = Double(DeepFilterNet3.sampleRate)

    init() {
        refreshDevices()
        // Let the window follow what the assistant is doing.
        assistantChanges = assistant.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    /// Replay, Repeat or Summary. Does nothing while stopped.
    func run(_ action: Assistant.Action) {
        guard isRunning else { return }
        assistant.run(action)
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
        meterTimer?.invalidate()
        meterTimer = nil
        inputLevel = 0
        voiceHistory = [Float](repeating: 0, count: Self.historyLength)
        delayMs = nil
        capture?.stop()
        capture = nil
        engine?.stop()
        engine = nil
        enhancer?.stop()
        enhancer = nil
        assistant.stop()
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
            assistant.engine = hearing
            assistant.start()
            startStatusTimer()
            startMeterTimer()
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
        if hearing == nil { hearing = HearingEngine() }
        guard let hearing else {
            throw NSError(domain: "HearingAid", code: 5, userInfo: [
                NSLocalizedDescriptionKey: "Could not start the sound engine.",
            ])
        }
        hearing.setBoost(boostDB)

        // macOS gives one AVAudioEngine a single I/O unit for both directions, so a separate mic and
        // headphones can't be set on it (error -10851). Capture with our own input-only unit instead,
        // and play through an AVAudioEngine that only has an output device.
        guard let inputID = inputID ?? AudioDevices.defaultDevice(input: true) else {
            throw NSError(domain: "HearingAid", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No microphone found.",
            ])
        }
        let capture = try MicCapture(deviceID: inputID)
        let engine = AVAudioEngine()
        if let outputID { try Self.setDevice(outputID, on: engine.outputNode) }

        let inputFormat = capture.format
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
        let meters = self.meters
        let scratch = self.scratch
        let transcriptFeed = assistant.transcript.feed
        let voiceOutput = assistant.voice.output

        // Capture side: mix to mono, convert to 48 kHz, feed both the enhancer and the bypass path.
        // The tap runs on an AVAudioEngine worker thread, not the real-time thread, so converting here is fine.
        let maxIn: AVAudioFrameCount = 1 << 15
        guard let monoBuffer = AVAudioPCMBuffer(pcmFormat: monoInput, frameCapacity: maxIn),
              let convertedBuffer = AVAudioPCMBuffer(
                pcmFormat: modelFormat,
                frameCapacity: AVAudioFrameCount(Double(maxIn) * Self.modelRate / inputFormat.sampleRate) + 64) else {
            throw NSError(domain: "HearingAid", code: 3, userInfo: [
                NSLocalizedDescriptionKey: "Could not allocate audio buffers.",
            ])
        }

        capture.onAudio = { buffer in
            guard let source = buffer.floatChannelData, let mono = monoBuffer.floatChannelData?[0] else { return }
            let n = min(Int(buffer.frameLength), Int(maxIn))
            memcpy(mono, source[0], n * MemoryLayout<Float>.size)
            monoBuffer.frameLength = AVAudioFrameCount(n)
            meters.input = max(meters.input, LiveCleaner.rms(mono, n))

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
            transcriptFeed.write(out, count: count)
        }

        // Playback side: cleaned speech (or the raw mic when cleanup is off), plus any spoken answer,
        // then HACore for Boost, the replay memory and the volume limit.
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
            var done = 0
            while done < n {
                let m = min(Scratch.capacity, n - done)
                if voiceOutput.read(into: scratch.voice, count: m) > 0 {
                    for i in 0..<m {
                        data[done + i] = data[done + i] * LiveCleaner.voiceDuck + scratch.voice[i]
                    }
                }
                done += m
            }
            hearing.process(data, count: n)
            meters.output = max(meters.output, LiveCleaner.rms(data, n))
            return noErr
        }
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: modelFormat)

        engine.prepare()
        try engine.start()
        do {
            try capture.start()
        } catch {
            engine.stop()
            throw error
        }
        self.capture = capture
        self.engine = engine
        self.enhancer = enhancer
        underrunHistory = []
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
            let underruns = enhancer.underruns
            self.underrunHistory.append(underruns)
            // Sound breaking up (more than 3 gaps in 5 s)? Step up to a bigger chunk, for the session.
            if self.underrunHistory.count > 6 { self.underrunHistory.removeFirst() }
            if self.underrunHistory.count == 6, underruns - self.underrunHistory[0] > 3, let next = self.delay.next {
                self.delay = next
                self.stop()
                self.startEngine()
                return
            }
            let ms = Int((enhancer.latencySeconds * 1_000).rounded())
            self.delayMs = ms
            self.status = "Listening · delay \(ms) ms · gaps \(underruns)"
        }
        statusTimer?.fire()
    }
}

extension LiveCleaner {
    static func rms(_ samples: UnsafePointer<Float>, _ count: Int) -> Float {
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<count { sum += samples[i] * samples[i] }
        return (sum / Float(count)).squareRoot()
    }

    /// Maps an RMS level to 0...1 on a -60...-10 dBFS scale, which suits speech in a room.
    static func displayLevel(_ rms: Float) -> Float {
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 60) / 50))
    }

    fileprivate func startMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            guard let self else { return }
            let room = Self.displayLevel(self.meters.input)
            let voice = Self.displayLevel(self.meters.output)
            self.meters.input = 0
            self.meters.output = 0
            // Light smoothing so the visual breathes instead of flickering.
            self.inputLevel = self.inputLevel * 0.6 + room * 0.4
            var history = self.voiceHistory
            history.removeFirst()
            history.append(voice)
            self.voiceHistory = history
        }
    }
}

/// Microphone capture from one chosen device, using an input-only Core Audio I/O unit.
/// Delivers mono float buffers at the device's own sample rate on the audio thread.
final class MicCapture {
    let format: AVAudioFormat
    var onAudio: ((AVAudioPCMBuffer) -> Void)?

    private var unit: AudioUnit
    private let buffer: AVAudioPCMBuffer

    init(deviceID: AudioDeviceID) throws {
        func check(_ status: OSStatus, _ what: String) throws {
            guard status == noErr else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                    NSLocalizedDescriptionKey: "Could not open the microphone (\(what), error \(status)).",
                ])
            }
        }
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw NSError(domain: "HearingAid", code: 4, userInfo: [
                NSLocalizedDescriptionKey: "Could not open the microphone (no audio unit).",
            ])
        }
        var newUnit: AudioUnit?
        try check(AudioComponentInstanceNew(component, &newUnit), "create")
        guard let unit = newUnit else { throw CocoaError(.featureUnsupported) }
        self.unit = unit

        let u32 = UInt32(MemoryLayout<UInt32>.size)
        var on: UInt32 = 1
        var off: UInt32 = 0
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, u32), "enable input")
        try check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, u32), "disable output")
        var device = deviceID
        try check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
            &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "select device")

        // Hardware side of the input bus gives the device's sample rate; ask for mono float at that rate.
        var hardware = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &hardware, &size), "read format")
        guard hardware.mSampleRate > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: hardware.mSampleRate, channels: 1) else {
            throw NSError(domain: "HearingAid", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "The selected microphone is not available.",
            ])
        }
        self.format = format
        var client = format.streamDescription.pointee
        try check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size), "set format")

        var maxFrames: UInt32 = 4096
        AudioUnitSetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &maxFrames, u32)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: maxFrames) else {
            throw CocoaError(.featureUnsupported)
        }
        self.buffer = buffer

        var callback = AURenderCallbackStruct(
            inputProc: { refCon, flags, timeStamp, bus, frames, _ in
                Unmanaged<MicCapture>.fromOpaque(refCon).takeUnretainedValue()
                    .render(flags, timeStamp, bus, frames)
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try check(AudioUnitSetProperty(
            unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)), "set callback")
        try check(AudioUnitInitialize(unit), "initialize")
    }

    deinit {
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
    }

    func start() throws {
        let status = AudioOutputUnitStart(unit)
        guard status == noErr else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "Could not start the microphone (error \(status)).",
            ])
        }
    }

    func stop() {
        AudioOutputUnitStop(unit)
    }

    private func render(
        _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ timeStamp: UnsafePointer<AudioTimeStamp>,
        _ bus: UInt32, _ frames: UInt32
    ) -> OSStatus {
        let n = min(frames, buffer.frameCapacity)
        // Set the length first: AVAudioPCMBuffer sizes its buffer list from frameLength.
        buffer.frameLength = n
        let list = buffer.mutableAudioBufferList
        list.pointee.mBuffers.mDataByteSize = n * UInt32(MemoryLayout<Float>.size)
        let status = AudioUnitRender(unit, flags, timeStamp, bus, n, list)
        guard status == noErr else { return status }
        onAudio?(buffer)
        return noErr
    }
}
