import CFFmpeg
import Foundation

/// Wait-free single-producer / single-consumer ring buffer for interleaved Float32 PCM audio
/// supporting dynamically switchable channel counts (stereo 2ch through 7.1 8ch) without reallocating.
/// Uses C11 atomic acquire/release counters and a seqlock clock snapshot so the real-time
/// CoreAudio render callback never acquires locks or allocates memory.
public final class SPSCAudioRingBuffer: @unchecked Sendable {
    public let capacityFrames: Int
    public let maxChannels: Int
    public let sampleRate: Int

    public var channels: Int {
        Int(ff_atomic_i64_load_acquire(activeChannelsPtr))
    }

    private let mask: Int
    private let storage: UnsafeMutablePointer<Float>
    private let activeChannelsPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let writeIndexPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let readIndexPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let discardUpToWriteIndexPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let requestedFlushEpochPtr: UnsafeMutablePointer<FFAtomicUInt64>
    private let appliedFlushEpochPtr: UnsafeMutablePointer<FFAtomicUInt64>
    private let clockSnapshotPtr: UnsafeMutablePointer<FFAudioClockSnapshot>

    public init(capacityFrames: Int = 65_536, channels: Int = 2, maxChannels: Int? = nil, sampleRate: Int = 48_000) {
        precondition(capacityFrames > 0 && (capacityFrames & (capacityFrames - 1)) == 0,
                     "capacityFrames must be a power of 2")
        let resolvedMax = max(channels, maxChannels ?? channels)
        precondition(resolvedMax >= 1 && resolvedMax <= 8, "Supported channels 1...8")
        self.capacityFrames = capacityFrames
        self.maxChannels = resolvedMax
        self.sampleRate = sampleRate
        self.mask = capacityFrames - 1
        self.storage = UnsafeMutablePointer<Float>.allocate(capacity: capacityFrames * resolvedMax)
        self.storage.initialize(repeating: 0, count: capacityFrames * resolvedMax)

        self.activeChannelsPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.writeIndexPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.readIndexPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.discardUpToWriteIndexPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.requestedFlushEpochPtr = UnsafeMutablePointer<FFAtomicUInt64>.allocate(capacity: 1)
        self.appliedFlushEpochPtr = UnsafeMutablePointer<FFAtomicUInt64>.allocate(capacity: 1)
        self.clockSnapshotPtr = UnsafeMutablePointer<FFAudioClockSnapshot>.allocate(capacity: 1)

        ff_atomic_i64_init(activeChannelsPtr, Int64(channels))
        ff_atomic_i64_init(writeIndexPtr, 0)
        ff_atomic_i64_init(readIndexPtr, 0)
        ff_atomic_i64_init(discardUpToWriteIndexPtr, 0)
        ff_atomic_u64_init(requestedFlushEpochPtr, 0)
        ff_atomic_u64_init(appliedFlushEpochPtr, 0)
        ff_audio_clock_init(clockSnapshotPtr)
    }

    deinit {
        storage.deinitialize(count: capacityFrames * maxChannels)
        storage.deallocate()
        activeChannelsPtr.deallocate()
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
    public func reset(initialPTS: Double = 0.0, epoch: UInt64 = 0, activeChannels: Int? = nil) {
        if let activeChannels {
            let clamped = max(1, min(maxChannels, activeChannels))
            ff_atomic_i64_store_release(activeChannelsPtr, Int64(clamped))
        }
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        ff_atomic_i64_store_release(readIndexPtr, writeIdx)
        ff_atomic_i64_store_release(discardUpToWriteIndexPtr, writeIdx)
        ff_atomic_u64_store_release(requestedFlushEpochPtr, epoch)
        ff_atomic_u64_store_release(appliedFlushEpochPtr, epoch)
        ff_audio_clock_update(clockSnapshotPtr, writeIdx, initialPTS, epoch)
    }

    /// Seek/flush coordinator-only: requests a non-blocking flush for `epoch`.
    public func requestFlush(epoch: UInt64, activeChannels: Int? = nil) {
        if let activeChannels {
            let clamped = max(1, min(maxChannels, activeChannels))
            ff_atomic_i64_store_release(activeChannelsPtr, Int64(clamped))
        }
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

        let chCount = max(1, min(maxChannels, channels))
        let readIdx = ff_atomic_i64_load_acquire(readIndexPtr)
        let writeIdx = ff_atomic_i64_load_acquire(writeIndexPtr)
        let freeFrames = max(0, capacityFrames - Int(writeIdx - readIdx))
        let toWrite = min(frameCount, freeFrames)
        guard toWrite > 0 else { return 0 }

        let startSlot = Int(writeIdx & Int64(mask))
        let firstPartFrames = min(toWrite, capacityFrames - startSlot)
        let secondPartFrames = toWrite - firstPartFrames

        if chCount == maxChannels {
            storage.advanced(by: startSlot * maxChannels)
                .update(from: samples, count: firstPartFrames * maxChannels)
            if secondPartFrames > 0 {
                storage.update(
                    from: samples.advanced(by: firstPartFrames * maxChannels),
                    count: secondPartFrames * maxChannels
                )
            }
        } else {
            for i in 0..<firstPartFrames {
                let dstBase = storage.advanced(by: (startSlot + i) * maxChannels)
                let srcBase = samples.advanced(by: i * chCount)
                for c in 0..<chCount {
                    dstBase[c] = srcBase[c]
                }
            }
            if secondPartFrames > 0 {
                for i in 0..<secondPartFrames {
                    let dstBase = storage.advanced(by: i * maxChannels)
                    let srcBase = samples.advanced(by: (firstPartFrames + i) * chCount)
                    for c in 0..<chCount {
                        dstBase[c] = srcBase[c]
                    }
                }
            }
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

    /// Consumer-only read into non-interleaved channel buffers (real-time audio thread safe).
    /// Supports arbitrary destination channel counts (`dstCount` in 1...8), upmixing mono/stereo or folding smoothly.
    @discardableResult
    public func readDeinterleaved(
        into destinations: UnsafeBufferPointer<UnsafeMutablePointer<Float>>,
        frameCount: Int
    ) -> Int {
        guard frameCount > 0, !destinations.isEmpty else { return 0 }
        let dstCount = destinations.count

        let state = consumerReadyReadState()
        guard state.ready else {
            for c in 0..<dstCount {
                destinations[c].initialize(repeating: 0, count: frameCount)
            }
            return 0
        }

        let srcChannels = max(1, min(maxChannels, channels))
        let readIdx = state.readIdx
        let toRead = min(frameCount, state.available)

        if toRead > 0 {
            let startSlot = Int(readIdx & Int64(mask))
            let firstPart = min(toRead, capacityFrames - startSlot)
            let secondPart = toRead - firstPart

            @inline(__always)
            func copyChunk(baseSlot: Int, count: Int, outOffset: Int) {
                let firstBase = storage.advanced(by: baseSlot * maxChannels)
                if srcChannels >= dstCount {
                    for i in 0..<count {
                        let framePtr = firstBase.advanced(by: i * maxChannels)
                        for c in 0..<dstCount {
                            destinations[c][outOffset + i] = framePtr[c]
                        }
                    }
                } else {
                    for i in 0..<count {
                        let framePtr = firstBase.advanced(by: i * maxChannels)
                        for c in 0..<dstCount {
                            destinations[c][outOffset + i] = c < srcChannels ? framePtr[c] : 0
                        }
                    }
                }
            }

            copyChunk(baseSlot: startSlot, count: firstPart, outOffset: 0)
            if secondPart > 0 {
                copyChunk(baseSlot: 0, count: secondPart, outOffset: firstPart)
            }

            ff_atomic_i64_store_release(readIndexPtr, readIdx + Int64(toRead))
        }

        if toRead < frameCount {
            let silenceCount = frameCount - toRead
            for c in 0..<dstCount {
                destinations[c].advanced(by: toRead).initialize(repeating: 0, count: silenceCount)
            }
        }

        return toRead
    }

    /// Consumer-only read into non-interleaved stereo channel buffers (real-time audio thread safe).
    /// Missing tail frames and pending flush intervals are zero-filled cleanly without consuming pre-seek frames.
    @discardableResult
    public func readDeinterleavedStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) -> Int {
        var ptrs = (left, right)
        return withUnsafeMutablePointer(to: &ptrs) { tuplePtr in
            tuplePtr.withMemoryRebound(to: UnsafeMutablePointer<Float>.self, capacity: 2) { bufPtr in
                readDeinterleaved(into: UnsafeBufferPointer(start: bufPtr, count: 2), frameCount: frameCount)
            }
        }
    }

    /// Consumer-only read returning interleaved samples (convenient for tests and diagnostics).
    @discardableResult
    public func readInterleaved(into dest: UnsafeMutablePointer<Float>, frameCount: Int) -> Int {
        guard frameCount > 0 else { return 0 }
        let chCount = max(1, min(maxChannels, channels))

        let state = consumerReadyReadState()
        guard state.ready else {
            dest.initialize(repeating: 0, count: frameCount * chCount)
            return 0
        }

        let readIdx = state.readIdx
        let toRead = min(frameCount, state.available)
        guard toRead > 0 else { return 0 }

        let startSlot = Int(readIdx & Int64(mask))
        let firstPart = min(toRead, capacityFrames - startSlot)
        let secondPart = toRead - firstPart

        if chCount == maxChannels {
            dest.update(from: storage.advanced(by: startSlot * maxChannels), count: firstPart * maxChannels)
            if secondPart > 0 {
                dest.advanced(by: firstPart * maxChannels).update(from: storage, count: secondPart * maxChannels)
            }
        } else {
            for i in 0..<firstPart {
                let src = storage.advanced(by: (startSlot + i) * maxChannels)
                let dst = dest.advanced(by: i * chCount)
                for c in 0..<chCount { dst[c] = src[c] }
            }
            if secondPart > 0 {
                for i in 0..<secondPart {
                    let src = storage.advanced(by: i * maxChannels)
                    let dst = dest.advanced(by: (firstPart + i) * chCount)
                    for c in 0..<chCount { dst[c] = src[c] }
                }
            }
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
