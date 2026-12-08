import Foundation
import os

/// A small float FIFO that carries audio from the input (sink) callback to the output (source) callback.
///
/// Both AVAudioEngine callbacks normally run on the same real-time I/O thread, so the lock is
/// effectively never contended. It only guards against the rare case where they do not.
final class RingBuffer {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    // Monotonic counters; the slot index is the counter modulo capacity.
    private var readCount = 0
    private var writeCount = 0

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
    }

    deinit {
        storage.deallocate()
        lock.deallocate()
    }

    func write(_ source: UnsafePointer<Float>, count: Int) {
        os_unfair_lock_lock(lock)
        for i in 0..<count {
            storage[(writeCount + i) % capacity] = source[i]
        }
        writeCount += count
        if writeCount - readCount > capacity {
            readCount = writeCount - capacity
        }
        os_unfair_lock_unlock(lock)
    }

    /// Reads up to `count` frames and fills the rest with silence. Returns the frames actually read.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        os_unfair_lock_lock(lock)
        let available = min(count, writeCount - readCount)
        for i in 0..<available {
            destination[i] = storage[(readCount + i) % capacity]
        }
        readCount += available
        os_unfair_lock_unlock(lock)
        if available < count {
            (destination + available).update(repeating: 0, count: count - available)
        }
        return available
    }

    /// Drops the oldest frames so that at most `frames` are waiting. This stops delay from building up.
    func discardOldest(keeping frames: Int) {
        os_unfair_lock_lock(lock)
        if writeCount - readCount > frames {
            readCount = writeCount - frames
        }
        os_unfair_lock_unlock(lock)
    }

    func reset() {
        os_unfair_lock_lock(lock)
        readCount = writeCount
        os_unfair_lock_unlock(lock)
    }
}
