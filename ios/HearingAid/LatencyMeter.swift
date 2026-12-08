import Foundation

/// Measures the sound loop delay: it plays a short beep in the earphones and times how long
/// the microphone takes to hear it.
///
/// Called from the audio thread through `analyzeInput` and `renderOutput`. Input and output keep
/// their own frame counters from engine start, so the result is accurate to about one I/O buffer.
final class LatencyMeter {
    private enum Phase {
        case idle
        case listeningForNoise
        case beepPending
        case waitingForBeep
    }

    private var phase: Phase = .idle
    private var startRequested = false
    private var sampleRate: Double = 48_000
    private var inputFrames: Int64 = 0
    private var outputFrames: Int64 = 0
    private var phaseStartFrame: Int64 = 0
    private var beepFrame: Int64 = 0
    private var noisePeak: Float = 0

    /// Called on the main queue with the loop delay in seconds, or nil if the beep was not heard.
    var onResult: ((TimeInterval?) -> Void)?

    func reset(sampleRate: Double) {
        self.sampleRate = sampleRate
        phase = .idle
        startRequested = false
        inputFrames = 0
        outputFrames = 0
    }

    /// Safe to call from the main thread; the audio thread picks the request up on its next buffer.
    func requestMeasurement() {
        startRequested = true
    }

    func analyzeInput(_ samples: UnsafePointer<Float>, count: Int) {
        defer { inputFrames += Int64(count) }

        if startRequested {
            startRequested = false
            noisePeak = 0
            phaseStartFrame = inputFrames
            phase = .listeningForNoise
        }

        switch phase {
        case .idle, .beepPending:
            break
        case .listeningForNoise:
            for i in 0..<count {
                noisePeak = max(noisePeak, abs(samples[i]))
            }
            if inputFrames - phaseStartFrame > Int64(0.3 * sampleRate) {
                phase = .beepPending
            }
        case .waitingForBeep:
            let threshold = max(noisePeak * 4, 0.01)
            for i in 0..<count {
                let frame = inputFrames + Int64(i)
                if frame >= beepFrame && abs(samples[i]) > threshold {
                    finish(Double(frame - beepFrame) / sampleRate)
                    return
                }
            }
            if inputFrames + Int64(count) - beepFrame > Int64(sampleRate) {
                finish(nil)
            }
        }
    }

    /// Writes into the output buffer while a measurement runs and returns true.
    /// Returns false when idle, so the normal audio path plays.
    func renderOutput(_ out: UnsafeMutablePointer<Float>, count: Int) -> Bool {
        defer { outputFrames += Int64(count) }

        switch phase {
        case .idle:
            return false
        case .listeningForNoise, .waitingForBeep:
            out.update(repeating: 0, count: count)
            return true
        case .beepPending:
            out.update(repeating: 0, count: count)
            // A 5 ms, 2 kHz beep at the start of this buffer.
            let beepLength = min(count, Int(0.005 * sampleRate))
            for i in 0..<beepLength {
                out[i] = 0.8 * Float(sin(2 * Double.pi * 2_000 * Double(i) / sampleRate))
            }
            beepFrame = outputFrames
            phase = .waitingForBeep
            return true
        }
    }

    private func finish(_ seconds: TimeInterval?) {
        phase = .idle
        let callback = onResult
        DispatchQueue.main.async {
            callback?(seconds)
        }
    }
}
