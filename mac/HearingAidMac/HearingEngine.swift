import Foundation
import HACore

/// The shared C engine (core/), placed after DeepFilterNet3 in the playback path.
///
/// Here it does three things:
///   - a real volume limiter in place of hard clipping (peaks never go above -6 dBFS),
///   - Boost as a clean gain before that limiter,
///   - a 40 second memory of the cleaned sound, for Replay.
/// Its own noise reduction (RNNoise) stays off, since DeepFilterNet3 already does that job.
/// It adds under 1 ms of delay. Hearing-loss tuning per ear and pitch is built in and stays
/// flat until the hearing test sets it.
final class HearingEngine {
    static let sampleRate: Float = 48_000

    private let state: OpaquePointer
    private let scratchIn: UnsafeMutablePointer<Float>
    private let scratchLeft: UnsafeMutablePointer<Float>
    private let scratchRight: UnsafeMutablePointer<Float>
    private let block = Int(HA_MAX_BLOCK)

    init?() {
        guard let st = ha_create(Self.sampleRate) else { return nil }
        state = st
        scratchIn = .allocate(capacity: block)
        scratchLeft = .allocate(capacity: block)
        scratchRight = .allocate(capacity: block)
        setBoost(0)
    }

    deinit {
        ha_destroy(state)
        scratchIn.deallocate()
        scratchLeft.deallocate()
        scratchRight.deallocate()
    }

    /// Safe to call from the main thread while audio runs (the engine hands settings over lock-free).
    func setBoost(_ db: Double) {
        var p = ha_params()
        ha_default_params(&p)
        p.master_gain_db = Float(db)
        p.max_output_dbfs = -6 // the engine's hard ceiling (HA_HARD_CEILING_DBFS)
        p.expansion_knee_db = -100 // no extra hiss gate: DeepFilterNet3 already removes noise
        p.denoise = 0
        ha_set_params(state, &p)
    }

    /// Processes mono audio in place. Called on the real-time audio thread; allocates nothing.
    func process(_ data: UnsafeMutablePointer<Float>, count: Int) {
        var done = 0
        while done < count {
            let m = min(block, count - done)
            scratchIn.update(from: data + done, count: m)
            ha_process(state, scratchIn, scratchLeft, scratchRight, Int32(m))
            (data + done).update(from: scratchLeft, count: m)
            done += m
        }
    }

    /// Plays the last `seconds` again at `speed` (0.5 to 1, pitch kept), with the live sound turned down.
    @discardableResult
    func replay(seconds: Double, speed: Double) -> Bool {
        ha_replay(state, Float(seconds), Float(speed)) != 0
    }

    func stopReplay() { ha_replay_stop(state) }
    var isReplaying: Bool { ha_replay_active(state) != 0 }
    var isLimiting: Bool { ha_limiter_active(state) != 0 }
}
