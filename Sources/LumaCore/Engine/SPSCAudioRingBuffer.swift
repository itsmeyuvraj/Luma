import CFFmpeg
import Foundation

/// Wait-free single-producer / single-consumer ring buffer for interleaved stereo Float32 PCM audio.
/// Uses C11 atomic acquire/release counters and a seqlock clock snapshot so the real-time
/// CoreAudio render callback never acquires locks or allocates memory.
public final class SPSCAudioRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    public let channels: Int
    public let sampleRate: Int

    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let writeIndexPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let readIndexPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let clockSnapshotPtr: UnsafeMutablePointer<FFAudioClockSnapshot>

    public init(capacityFrames: Int = 65_536, channels: Int = 2, sampleRate: Int = 48_000) {
        precondition(capacityFrames > 0 && (capacityFrames & (capacityFrames - 1)) == 0,
                     "capacityFrames must be a power of 2")
        self.capacityFrames = capacityFrames
        self.channels = channels
        self.sampleRate = sampleRate
        self.mask = capacityFrames - 1
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames * channels)
        self.storage.initialize(repeating: 0, count: capacityFrames * channels)

        self.writeIndexPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.readIndexPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.clockSnapshotPtr = UnsafeMutablePointer<FFAudioClockSnapshot>.allocate(capacity: 1)

        ff_atomic_i64_init(writeIndexPtr, 0)
        ff_atomic_i64_init(readIndexPtr, 0)
        ff_audio_clock_init(clockSnapshotPtr)
    }

    deinit {
        storage.deinitialize(count: capacityFrames * channels)
        storage.deallocate()
        writeIndexPtr.deallocate()
        readIndexPtr.deallocate()
        clockSnapshotPtr.deallocate()
    }

    public var availableToReadFrames: Int {
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        return max(0, Int(writeIdx - readIdx))
    }

    public var availableToWriteFrames: Int {
        capacityFrames - availableToReadFrames
    }

    /// Producer-side reset (call only when producer and consumer are quiesced/stopped or at seek epoch).
    public func reset(initialPTS: Double = 0.0) {
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        ff_atomic_i64_store_release(readIndexPtr, writeIdx)
        ff_audio_clock_update(clockSnapshotPtr, writeIdx, initialPTS)
    }

    /// Producer-only write of interleaved Float32 samples. Returns number of frames actually written.
    @discardableResult
    public func write(
        samples: UnsafePointer<Float>,
        frameCount: Int,
        chunkEndPTS: Double? = nil
    ) -> Int {
        guard frameCount > 0 else { return 0 }

        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let freeFrames = capacityFrames - Int(writeIdx - readIdx)
        let toWrite = min(frameCount, freeFrames)
        guard toWrite > 0 else { return 0 }

        let startSlot = Int(writeIdx & Int64(mask))
        let firstPartFrames = min(toWrite, capacityFrames - startSlot)
        let secondPartFrames = toWrite - firstPartFrames

        storage.advanced(by: startSlot * channels)
            .update(from: samples, count: firstPartFrames * channels)

        if secondPartFrames > 0 {
            storage.update(
                from: samples.advanced(by: firstPartFrames * channels),
                count: secondPartFrames * channels
            )
        }

        let newWriteIdx = writeIdx + Int64(toWrite)
        if let endPTS = chunkEndPTS {
            ff_audio_clock_update(clockSnapshotPtr, newWriteIdx, endPTS)
        }
        ff_atomic_i64_store_release(writeIndexPtr, newWriteIdx)
        return toWrite
    }

    /// Consumer-only read into non-interleaved stereo channel buffers (real-time audio thread safe).
    /// Missing tail frames are zero-filled cleanly so there is never stale buffer garbage.
    @discardableResult
    public func readDeinterleavedStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        guard frameCount > 0, channels == 2 else { return 0 }

        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let available = max(0, Int(writeIdx - readIdx))
        let toRead = min(frameCount, available)

        if toRead > 0 {
            let startSlot = Int(readIdx & Int64(mask))
            let firstPart = min(toRead, capacityFrames - startSlot)
            let secondPart = toRead - firstPart

            var outIdx = 0
            let firstBase = storage.advanced(by: startSlot * 2)
            for i in 0..<firstPart {
                left[outIdx] = firstBase[i * 2]
                right[outIdx] = firstBase[i * 2 + 1]
                outIdx += 1
            }

            if secondPart > 0 {
                for i in 0..<secondPart {
                    left[outIdx] = storage[i * 2]
                    right[outIdx] = storage[i * 2 + 1]
                    outIdx += 1
                }
            }

            ff_atomic_i64_store_release(readIndexPtr, readIdx + Int64(toRead))
        }

        if toRead < frameCount {
            let silenceCount = frameCount - toRead
            left.advanced(by: toRead).initialize(repeating: 0, count: silenceCount)
            right.advanced(by: toRead).initialize(repeating: 0, count: silenceCount)
        }

        return toRead
    }

    /// Consumer-only read returning interleaved samples (convenient for tests and diagnostics).
    @discardableResult
    public func readInterleaved(into dest: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let available = max(0, Int(writeIdx - readIdx))
        let toRead = min(frameCount, available)
        guard toRead > 0 else { return 0 }

        let startSlot = Int(readIdx & Int64(mask))
        let firstPart = min(toRead, capacityFrames - startSlot)
        let secondPart = toRead - firstPart

        dest.update(from: storage.advanced(by: startSlot * channels), count: firstPart * channels)
        if secondPart > 0 {
            dest.advanced(by: firstPart * channels).update(from: storage, count: secondPart * channels)
        }

        ff_atomic_i64_store_release(readIndexPtr, readIdx + Int64(toRead))
        return toRead
    }

    /// Returns the media timestamp currently being consumed at the audio output.
    public func currentMediaPTS(outputLatencySeconds: Double = 0.0) -> Double? {
        var snapshotWritten: Int64 = 0
        var endPTS: Double = 0.0
        ff_audio_clock_read(clockSnapshotPtr, &snapshotWritten, &endPTS)

        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let queuedFrames = snapshotWritten - readIdx
        if queuedFrames < 0 {
            return endPTS
        }
        return max(0.0, endPTS - (Double(queuedFrames) / Double(sampleRate)) - outputLatencySeconds)
    }
}
