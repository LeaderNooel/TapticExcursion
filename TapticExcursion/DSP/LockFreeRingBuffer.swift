import Foundation
import Synchronization

/// Real-time safe single-producer, single-consumer (SPSC) lock-free ring buffer for mono `Float` audio samples.
///
/// The CoreAudio HAL I/O callback acts as the sole producer and never allocates, locks, or invokes Objective-C/ARC.
/// The high-priority DSP consumer drains fixed 10 ms hops for sub-bass analysis and haptic packet dispatch.
final class LockFreeRingBuffer: @unchecked Sendable {
    let capacity: Int
    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    /// Creates a ring buffer whose capacity is rounded up to a power of two (minimum 2048 samples).
    init(minimumCapacity: Int = 16_384) {
        var size = 2048
        while size < minimumCapacity {
            size <<= 1
        }
        self.capacity = size
        self.mask = size - 1
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: size)
        self.storage.initialize(repeating: 0, count: size)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    /// Resets read/write cursors. Call only when producer and consumer are stopped.
    func reset() {
        writeIndex.store(0, ordering: .releasing)
        readIndex.store(0, ordering: .releasing)
    }

    /// Number of samples currently available to read.
    var availableToRead: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        return w &- r
    }

    /// Real-time safe write called from the CoreAudio I/O thread.
    /// Drops excess samples if the buffer is full rather than blocking.
    @discardableResult
    func write(from source: UnsafePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }

        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        let freeSpace = capacity - (w &- r)
        let toWrite = min(count, freeSpace)
        guard toWrite > 0 else { return 0 }

        let startOffset = w & mask
        let firstPart = min(toWrite, capacity - startOffset)
        storage.advanced(by: startOffset).update(from: source, count: firstPart)

        let secondPart = toWrite - firstPart
        if secondPart > 0 {
            storage.update(from: source.advanced(by: firstPart), count: secondPart)
        }

        writeIndex.store(w &+ toWrite, ordering: .releasing)
        return toWrite
    }

    /// Consumer-side read into a pre-allocated buffer.
    @discardableResult
    func read(into destination: UnsafeMutablePointer<Float>, count: Int) -> Int {
        guard count > 0 else { return 0 }

        let r = readIndex.load(ordering: .relaxed)
        let w = writeIndex.load(ordering: .acquiring)
        let available = w &- r
        let toRead = min(count, available)
        guard toRead > 0 else { return 0 }

        let startOffset = r & mask
        let firstPart = min(toRead, capacity - startOffset)
        destination.update(from: storage.advanced(by: startOffset), count: firstPart)

        let secondPart = toRead - firstPart
        if secondPart > 0 {
            destination.advanced(by: firstPart).update(from: storage, count: secondPart)
        }

        readIndex.store(r &+ toRead, ordering: .releasing)
        return toRead
    }
}
