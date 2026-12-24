import Foundation
import Synchronization

/// A single-producer/single-consumer float ring buffer.
///
/// The producer is Core Audio's realtime IOProc, so `write` never allocates,
/// locks, or blocks; it drops frames rather than stall the audio thread. The
/// consumer is the scratch-file writer thread.
final class RingBuffer: @unchecked Sendable {
    private let storage: UnsafeMutablePointer<Float>
    private let capacity: Int

    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)
    private let dropped = Atomic<Int>(0)

    /// - Parameter capacityFrames: capacity in frames; the buffer holds
    ///   `capacityFrames * channels` samples.
    init(capacityFrames: Int, channels: Int) {
        capacity = capacityFrames * channels
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit {
        storage.deinitialize(count: capacity)
        storage.deallocate()
    }

    var droppedSamples: Int { dropped.load(ordering: .relaxed) }

    /// Realtime-safe. Copies `count` samples in, dropping them all if they do not fit.
    /// Returns whether they were accepted: dropped samples never reach the tape, so
    /// the caller must not advance its clock for them.
    func write(_ source: UnsafePointer<Float>, count: Int) -> Bool {
        let write = writeIndex.load(ordering: .relaxed)
        let read = readIndex.load(ordering: .acquiring)

        let used = write &- read
        guard capacity - used >= count else {
            dropped.wrappingAdd(count, ordering: .relaxed)
            return false
        }

        let offset = write % capacity
        let firstChunk = min(count, capacity - offset)
        storage.advanced(by: offset).update(from: source, count: firstChunk)
        if firstChunk < count {
            storage.update(from: source.advanced(by: firstChunk), count: count - firstChunk)
        }

        writeIndex.store(write &+ count, ordering: .releasing)
        return true
    }

    /// Consumer side. Hands the readable samples to `body` and advances past them.
    /// Returns the number of samples consumed.
    @discardableResult
    func read(into scratch: inout [Float], body: (ArraySlice<Float>) -> Void) -> Int {
        let read = readIndex.load(ordering: .relaxed)
        let write = writeIndex.load(ordering: .acquiring)
        let available = write &- read
        guard available > 0 else { return 0 }

        let count = min(available, scratch.count)
        let offset = read % capacity
        let firstChunk = min(count, capacity - offset)

        scratch.withUnsafeMutableBufferPointer { destination in
            destination.baseAddress!.update(from: storage.advanced(by: offset), count: firstChunk)
            if firstChunk < count {
                destination.baseAddress!.advanced(by: firstChunk)
                    .update(from: storage, count: count - firstChunk)
            }
        }
        body(scratch[0..<count])

        readIndex.store(read &+ count, ordering: .releasing)
        return count
    }
}
