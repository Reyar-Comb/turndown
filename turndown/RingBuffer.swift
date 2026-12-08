import Foundation
import Synchronization

/// Lock-free Single-Producer Single-Consumer ring buffer for Float32 audio samples.
/// Safe to use between Core Audio's real-time IO thread and the DSP worker thread.
nonisolated final class AudioRingBuffer: @unchecked Sendable {
    private let capacity: Int
    private let mask: Int
    private let buffer: UnsafeMutablePointer<Float>
    private let writeIndex = Atomic<Int>(0)
    private let readIndex = Atomic<Int>(0)

    /// Capacity will be rounded up to a power of two.
    init(minCapacity: Int) {
        var cap = 1
        while cap < minCapacity {
            cap <<= 1
        }
        self.capacity = cap
        self.mask = cap - 1
        self.buffer = UnsafeMutablePointer<Float>.allocate(capacity: cap)
        self.buffer.initialize(repeating: 0, count: cap)
    }

    deinit {
        buffer.deallocate()
    }

    var availableToRead: Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        return w &- r
    }

    var availableToWrite: Int {
        let w = writeIndex.load(ordering: .relaxed)
        let r = readIndex.load(ordering: .acquiring)
        return capacity - (w &- r)
    }

    func reset() {
        readIndex.store(0, ordering: .releasing)
        writeIndex.store(0, ordering: .releasing)
    }

    @discardableResult
    func write(_ src: UnsafePointer<Float>, count: Int) -> Int {
        let r = readIndex.load(ordering: .acquiring)
        let w = writeIndex.load(ordering: .relaxed)
        let freeSpace = capacity - (w &- r)
        let toWrite = min(count, freeSpace)
        if toWrite <= 0 { return 0 }

        let start = w & mask
        let firstPart = min(toWrite, capacity - start)
        buffer.advanced(by: start).update(from: src, count: firstPart)
        if firstPart < toWrite {
            buffer.update(from: src.advanced(by: firstPart), count: toWrite - firstPart)
        }

        writeIndex.store(w &+ toWrite, ordering: .releasing)
        return toWrite
    }

    @discardableResult
    func read(into dst: UnsafeMutablePointer<Float>, count: Int) -> Int {
        let w = writeIndex.load(ordering: .acquiring)
        let r = readIndex.load(ordering: .relaxed)
        let avail = w &- r
        let toRead = min(count, avail)
        if toRead <= 0 { return 0 }

        let start = r & mask
        let firstPart = min(toRead, capacity - start)
        dst.update(from: buffer.advanced(by: start), count: firstPart)
        if firstPart < toRead {
            dst.advanced(by: firstPart).update(from: buffer, count: toRead - firstPart)
        }

        readIndex.store(r &+ toRead, ordering: .releasing)
        return toRead
    }
}
