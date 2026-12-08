import Foundation

/// Values set by the UI and read by the audio thread.
/// Plain Float and Bool reads and writes are good enough for this prototype.
final class ProcessingSettings {
    /// Overall gain in dB.
    var gainDB: Float = 0
    /// High-shelf boost above about 2 kHz in dB, where most consonant detail lives.
    var trebleDB: Float = 6
    var muted = false
    /// Cuts rumble below about 250 Hz (fans, air conditioning, traffic hum). Speech is mostly above it.
    var lowCutEnabled = true
}

/// One step of audio processing, run on the real-time audio thread. Must not allocate or block.
protocol AudioProcessor: AnyObject {
    /// Delay the processor adds, in seconds. Speech enhancement models will report theirs here.
    var latency: TimeInterval { get }
    func prepare(sampleRate: Double)
    func process(_ samples: UnsafeMutablePointer<Float>, count: Int)
}

/// Milestone 2 processing chain: treble boost, gain and a safety limiter.
/// The speech enhancement model (DeepFilterNet or RNNoise) slots in before the treble boost in milestone 3.
final class SpeechProcessor: AudioProcessor {
    let settings: ProcessingSettings
    private var shelf = Biquad()
    private var lowCut = Biquad()
    private var sampleRate: Double = 48_000
    private var appliedTrebleDB: Float = .nan
    private var limiterGain: Float = 1
    private var limiterRelease: Float = 0

    /// Output never goes above about -6 dBFS, to protect hearing and reduce feedback squeal.
    private let ceiling: Float = 0.5

    init(settings: ProcessingSettings) {
        self.settings = settings
    }

    var latency: TimeInterval { 0 }

    func prepare(sampleRate: Double) {
        self.sampleRate = sampleRate
        shelf.reset()
        lowCut.reset()
        lowCut.setHighPass(frequency: 250, sampleRate: sampleRate)
        appliedTrebleDB = .nan
        limiterGain = 1
        // Recover from a gain reduction over roughly 100 ms.
        limiterRelease = Float(1 / (0.1 * sampleRate))
    }

    func process(_ samples: UnsafeMutablePointer<Float>, count: Int) {
        let trebleDB = settings.trebleDB
        if trebleDB != appliedTrebleDB {
            shelf.setHighShelf(frequency: 2_000, gainDB: trebleDB, sampleRate: sampleRate)
            appliedTrebleDB = trebleDB
        }
        let gain = powf(10, settings.gainDB / 20)
        let lowCutEnabled = settings.lowCutEnabled

        for i in 0..<count {
            var x = samples[i]
            if lowCutEnabled {
                x = lowCut.process(x)
            }
            x = shelf.process(x) * gain
            let peak = abs(x)
            if peak * limiterGain > ceiling {
                limiterGain = ceiling / peak
            } else {
                limiterGain = min(1, limiterGain + limiterRelease)
            }
            samples[i] = x * limiterGain
        }
    }
}

/// A biquad filter in direct form I, with coefficients from the RBJ Audio EQ Cookbook.
struct Biquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0, a1: Float = 0, a2: Float = 0
    private var x1: Float = 0, x2: Float = 0, y1: Float = 0, y2: Float = 0

    mutating func reset() {
        x1 = 0; x2 = 0; y1 = 0; y2 = 0
    }

    mutating func setHighShelf(frequency: Double, gainDB: Float, sampleRate: Double) {
        let a = pow(10, Double(gainDB) / 40)
        let w0 = 2 * Double.pi * frequency / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / 2 * sqrt(2.0) // shelf slope S = 1
        let twoSqrtAAlpha = 2 * sqrt(a) * alpha

        let nb0 = a * ((a + 1) + (a - 1) * cosW0 + twoSqrtAAlpha)
        let nb1 = -2 * a * ((a - 1) + (a + 1) * cosW0)
        let nb2 = a * ((a + 1) + (a - 1) * cosW0 - twoSqrtAAlpha)
        let na0 = (a + 1) - (a - 1) * cosW0 + twoSqrtAAlpha
        let na1 = 2 * ((a - 1) - (a + 1) * cosW0)
        let na2 = (a + 1) - (a - 1) * cosW0 - twoSqrtAAlpha

        b0 = Float(nb0 / na0)
        b1 = Float(nb1 / na0)
        b2 = Float(nb2 / na0)
        a1 = Float(na1 / na0)
        a2 = Float(na2 / na0)
    }

    mutating func setHighPass(frequency: Double, sampleRate: Double, q: Double = 0.707) {
        let w0 = 2 * Double.pi * frequency / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2 * q)

        let na0 = 1 + alpha
        b0 = Float(((1 + cosW0) / 2) / na0)
        b1 = Float(-(1 + cosW0) / na0)
        b2 = Float(((1 + cosW0) / 2) / na0)
        a1 = Float((-2 * cosW0) / na0)
        a2 = Float((1 - alpha) / na0)
    }

    mutating func process(_ x: Float) -> Float {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        x2 = x1; x1 = x
        y2 = y1; y1 = y
        return y
    }
}
