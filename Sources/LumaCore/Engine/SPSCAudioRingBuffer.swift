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
    private let discardUpToWriteIndexPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let requestedFlushEpochPtr: UnsafeMutablePointer<FFAtomicUInt64>
    private let appliedFlushEpochPtr: UnsafeMutablePointer<FFAtomicUInt64>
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
        self.discardUpToWriteIndexPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.requestedFlushEpochPtr = UnsafeMutablePointer<FFAtomicUInt64>.allocate(capacity: 1)
        self.appliedFlushEpochPtr = UnsafeMutablePointer<FFAtomicUInt64>.allocate(capacity: 1)
        self.clockSnapshotPtr = UnsafeMutablePointer<FFAudioClockSnapshot>.allocate(capacity: 1)

        ff_atomic_i64_init(writeIndexPtr, 0)
        ff_atomic_i64_init(readIndexPtr, 0)
        ff_atomic_i64_init(discardUpToWriteIndexPtr, 0)
        ff_atomic_u64_init(requestedFlushEpochPtr, 0)
        ff_atomic_u64_init(appliedFlushEpochPtr, 0)
        ff_audio_clock_init(clockSnapshotPtr)
    }

    deinit {
        storage.deinitialize(count: capacityFrames * channels)
        storage.deallocate()
        writeIndexPtr.deallocate()
        readIndexPtr.deallocate()
        discardUpToWriteIndexPtr.deallocate()
        requestedFlushEpochPtr.deallocate()
        appliedFlushEpochPtr.deallocate()
        clockSnapshotPtr.deallocate()
    }

    public var availableToReadFrames: Int {
        let reqEpoch = ff_atomic_u64_load_acquire(requestedFlushEpochPtr)
        let appEpoch = ff_atomic_u64_load_acquire(appliedFlushEpochPtr)
        if appEpoch < reqEpoch {
            return 0
        }
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let discardIdx = ff_atomic_i64_load_acquire(discardUpToWriteIndexPtr)
        let effectiveReadIdx = max(readIdx, discardIdx)
        return max(0, Int(writeIdx - effectiveReadIdx))
    }

    public var availableToWriteFrames: Int {
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        return max(0, capacityFrames - max(0, Int(writeIdx - readIdx)))
    }

    /// Quiesced reset (call ONLY when both producer and consumer are stopped/quiesced).
    public func reset(initialPTS: Double = 0.0, epoch: UInt64 = 0) {
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        ff_atomic_i64_store_release(readIndexPtr, writeIdx)
        ff_atomic_i64_store_release(discardUpToWriteIndexPtr, writeIdx)
        ff_atomic_u64_store_release(requestedFlushEpochPtr, epoch)
        ff_atomic_u64_store_release(appliedFlushEpochPtr, epoch)
        ff_audio_clock_update(clockSnapshotPtr, writeIdx, initialPTS, epoch)
    }

    /// Seek/flush coordinator-only: requests a non-blocking flush for `epoch`.
    public func requestFlush(epoch: UInt64) {
        ff_atomic_u64_store_release(requestedFlushEpochPtr, epoch)
    }

    /// Producer-only: atomically discards pre-seek queued frames and publishes the new epoch snapshot.
    public func applyFlush(targetPTS: Double, epoch: UInt64) {
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        ff_atomic_i64_store_release(discardUpToWriteIndexPtr, writeIdx)
        ff_audio_clock_update(clockSnapshotPtr, writeIdx, targetPTS, epoch)
        ff_atomic_u64_store_release(appliedFlushEpochPtr, epoch)
    }

    /// Producer-only write of interleaved Float32 samples. Returns number of frames actually written.
    @discardableResult
    public func write(
        samples: UnsafePointer<Float>,
        frameCount: Int,
        chunkStartPTS: Double? = nil,
        epoch: UInt64? = nil
    ) -> Int {
        guard frameCount > 0 else { return 0 }

        let reqEpoch = ff_atomic_u64_load_acquire(requestedFlushEpochPtr)
        if let epoch, epoch < reqEpoch {
            return 0
        }

        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let freeFrames = max(0, capacityFrames - Int(writeIdx - readIdx))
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
        if let startPTS = chunkStartPTS {
            let endPTS = startPTS + Double(toWrite) / Double(sampleRate)
            let snapshotEpoch = epoch ?? ff_atomic_u64_load_acquire(appliedFlushEpochPtr)
            ff_audio_clock_update(clockSnapshotPtr, newWriteIdx, endPTS, snapshotEpoch)
        }
        ff_atomic_i64_store_release(writeIndexPtr, newWriteIdx)
        return toWrite
    }

    @inline(__always)
    private func consumerReadyReadState() -> (ready: Bool, readIdx: Int64, available: Int) {
        let reqEpoch = ff_atomic_u64_load_acquire(requestedFlushEpochPtr)
        let appEpoch = ff_atomic_u64_load_acquire(appliedFlushEpochPtr)
        if appEpoch < reqEpoch {
            return (false, 0, 0)
        }

        let discardIdx = ff_atomic_i64_load_acquire(discardUpToWriteIndexPtr)
        var readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        if readIdx < discardIdx {
            readIdx = discardIdx
            ff_atomic_i64_store_release(readIndexPtr, readIdx)
        }

        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let available = max(0, Int(writeIdx - readIdx))
        return (true, readIdx, available)
    }

    /// Consumer-only read into non-interleaved stereo channel buffers (real-time audio thread safe).
    /// Missing tail frames and pending flush intervals are zero-filled cleanly without consuming pre-seek frames.
    @discardableResult
    public func readDeinterleavedStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        guard frameCount > 0, channels == 2 else { return 0 }

        let state = consumerReadyReadState()
        guard state.ready else {
            left.initialize(repeating: 0, count: frameCount)
            right.initialize(repeating: 0, count: frameCount)
            return 0
        }

        let readIdx = state.readIdx
        let toRead = min(frameCount, state.available)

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

        let state = consumerReadyReadState()
        guard state.ready else {
            dest.initialize(repeating: 0, count: frameCount * channels)
            return 0
        }

        let readIdx = state.readIdx
        let toRead = min(frameCount, state.available)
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

    /// Returns the media timestamp currently being consumed at the audio output,
    /// or `nil` while a seek flush is pending or the snapshot belongs to an older epoch.
    public func currentMediaPTS(expectedEpoch: UInt64? = nil, outputLatencySeconds: Double = 0.0) -> Double? {
        let reqEpoch = ff_atomic_u64_load_acquire(requestedFlushEpochPtr)
        let appEpoch = ff_atomic_u64_load_acquire(appliedFlushEpochPtr)
        guard appEpoch >= reqEpoch else { return nil }

        var snapshotWritten: Int64 = 0
        var endPTS: Double = 0.0
        var snapshotEpoch: UInt64 = 0
        ff_audio_clock_read(clockSnapshotPtr, &snapshotWritten, &endPTS, &snapshotEpoch)
        if let expectedEpoch, snapshotEpoch != expectedEpoch {
            return nil
        }

        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let discardIdx = ff_atomic_i64_load_acquire(discardUpToWriteIndexPtr)
        let effectiveReadIdx = max(readIdx, discardIdx)
        let queuedFrames = snapshotWritten - effectiveReadIdx
        if queuedFrames < 0 {
            return endPTS
        }
        return max(0.0, endPTS - (Double(queuedFrames) / Double(sampleRate)) - outputLatencySeconds)
    }
}
