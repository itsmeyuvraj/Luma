import CFFmpeg
import Foundation

public final class AudioDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var resampler: OpaquePointer?
    private var streamTimeBase: Double = 1.0 / 1000.0
    private var outputSampleRate: Int
    private var outputChannels: Int = 2
    private var downmixSettings: AudioDownmixSettings = .default
    private var requestedConfigVersion: UInt64 = 0
    private var appliedConfigVersion: UInt64 = 0

    private var activeEpoch: UInt64 = 0
    private var flushedCodecEpoch: UInt64 = 0
    private var drainedEOFEpoch: UInt64?
    private var discardUntilPTS: TimeInterval?

    private var decodeThread: Thread?
    private var loopFinishedSemaphore: DispatchSemaphore?
    private let backpressureCondition = NSCondition()
    private var shouldStop = false

    private let packetQueue: PacketQueue
    private let ringBuffer: SPSCAudioRingBuffer

    public init(
        packetQueue: PacketQueue,
        ringBuffer: SPSCAudioRingBuffer,
        outputSampleRate: Int = 48_000
    ) {
        self.packetQueue = packetQueue
        self.ringBuffer = ringBuffer
        self.outputSampleRate = outputSampleRate
    }

    deinit {
        stop()
    }

    public var reachedEOF: Bool {
        lock.lock()
        defer { lock.unlock() }
        return drainedEOFEpoch == activeEpoch
    }

    public func configure(
        stream: UnsafeMutablePointer<AVStream>,
        epoch: UInt64,
        outputChannels: Int = 2,
        downmixSettings: AudioDownmixSettings = .default
    ) throws {
        stop()

        var outCtx: UnsafeMutablePointer<AVCodecContext>?
        var errBuf = [CChar](repeating: 0, count: 256)
        let ret = ff_open_audio_decoder(stream, &outCtx, &errBuf, errBuf.count)
        guard ret >= 0, let openedCtx = outCtx else {
            throw DemuxerError.openFailed(stringFromCBuffer(errBuf))
        }

        let resolvedChannels = max(2, min(ringBuffer.maxChannels, outputChannels))
        var swr: OpaquePointer?
        let swrRet = ff_create_custom_float_resampler(
            openedCtx,
            Int32(resolvedChannels),
            Int32(outputSampleRate),
            Double(downmixSettings.centerGain),
            Double(downmixSettings.surroundGain),
            Double(downmixSettings.lfeGain),
            &swr
        )
        guard swrRet >= 0, let createdSwr = swr else {
            avcodec_free_context(&outCtx)
            throw DemuxerError.openFailed(ffmpegErrorString(swrRet))
        }

        let tb = ff_rational_to_double(stream.pointee.time_base)

        lock.lock()
        self.codecContext = openedCtx
        self.resampler = createdSwr
        self.streamTimeBase = tb > 0 ? tb : (1.0 / 1000.0)
        self.outputChannels = resolvedChannels
        self.downmixSettings = downmixSettings
        self.requestedConfigVersion &+= 1
        self.appliedConfigVersion = self.requestedConfigVersion
        self.activeEpoch = epoch
        self.flushedCodecEpoch = epoch
        self.drainedEOFEpoch = nil
        self.discardUntilPTS = nil
        self.shouldStop = false
        lock.unlock()

        ringBuffer.reset(initialPTS: 0, epoch: epoch, activeChannels: resolvedChannels)
    }

    public func updateResamplerConfiguration(outputChannels: Int, downmixSettings: AudioDownmixSettings) {
        lock.lock()
        let clampedChannels = max(2, min(ringBuffer.maxChannels, outputChannels))
        self.outputChannels = clampedChannels
        self.downmixSettings = downmixSettings
        self.requestedConfigVersion &+= 1
        lock.unlock()
    }

    public func start() {
        lock.lock()
        defer { lock.unlock() }
        guard codecContext != nil, decodeThread == nil else { return }
        shouldStop = false
        let sem = DispatchSemaphore(value: 0)
        loopFinishedSemaphore = sem
        let thread = Thread { [weak self] in
            defer { sem.signal() }
            self?.decodeLoop()
        }
        thread.name = "com.luma.audiodecoder"
        thread.qualityOfService = .userInitiated
        decodeThread = thread
        thread.start()
    }

    public func flushForSeek(newEpoch: UInt64, discardUntil targetPTS: TimeInterval?) {
        lock.lock()
        guard newEpoch >= activeEpoch else {
            lock.unlock()
            return
        }
        ringBuffer.requestFlush(epoch: newEpoch)
        activeEpoch = newEpoch
        drainedEOFEpoch = nil
        discardUntilPTS = targetPTS
        lock.unlock()
        backpressureCondition.lock()
        backpressureCondition.broadcast()
        backpressureCondition.unlock()
    }

    public func beginStop() {
        lock.lock()
        shouldStop = true
        drainedEOFEpoch = nil
        let hasThread = (decodeThread != nil)
        lock.unlock()

        backpressureCondition.lock()
        backpressureCondition.broadcast()
        backpressureCondition.unlock()

        if hasThread {
            packetQueue.abort()
        }
    }

    public func finishStop() {
        lock.lock()
        let sem = loopFinishedSemaphore
        let thread = decodeThread
        lock.unlock()

        if let sem {
            sem.wait()
        } else if let thread, !thread.isFinished {
            while !thread.isFinished {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        lock.lock()
        decodeThread = nil
        loopFinishedSemaphore = nil
        drainedEOFEpoch = nil
        if resampler != nil {
            swr_free(&resampler)
        }
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        lock.unlock()
    }

    public func stop() {
        beginStop()
        finishStop()
    }

    private func decodeLoop() {
        guard let frame = av_frame_alloc() else { return }
        defer {
            var framePtr: UnsafeMutablePointer<AVFrame>? = frame
            av_frame_free(&framePtr)
        }

        var scratch = [Float](repeating: 0, count: 16_384 * max(2, ringBuffer.maxChannels))
        var runningPTS: TimeInterval = 0

        while true {
            lock.lock()
            let stopFlag = shouldStop
            lock.unlock()
            if stopFlag { break }

            switch packetQueue.pop() {
            case .aborted:
                return

            case .eof:
                let eofEpoch = packetQueue.epoch
                drainDecoderOnEOF(
                    using: frame,
                    scratch: &scratch,
                    runningPTS: &runningPTS,
                    expectedEpoch: eofEpoch
                )
                lock.lock()
                if !shouldStop && activeEpoch == eofEpoch {
                    drainedEOFEpoch = eofEpoch
                }
                lock.unlock()
                packetQueue.waitAfterEOF(expectedEpoch: eofEpoch)

            case .packet(let packetBox):
                lock.lock()
                let expectedEpoch = activeEpoch
                guard packetBox.epoch == expectedEpoch, let ctx = codecContext else {
                    lock.unlock()
                    continue
                }
                let needsFlush = (flushedCodecEpoch != expectedEpoch)
                if needsFlush {
                    flushedCodecEpoch = expectedEpoch
                }
                let targetPTSForFlush = discardUntilPTS ?? 0.0
                let needsResamplerRebuild = (appliedConfigVersion != requestedConfigVersion)
                let desiredChannels = outputChannels
                let desiredDownmix = downmixSettings
                let targetConfigVersion = requestedConfigVersion
                let swrForFlush = resampler
                lock.unlock()

                if needsResamplerRebuild {
                    var newSwr: OpaquePointer?
                    let buildRet = ff_create_custom_float_resampler(
                        ctx,
                        Int32(desiredChannels),
                        Int32(outputSampleRate),
                        Double(desiredDownmix.centerGain),
                        Double(desiredDownmix.surroundGain),
                        Double(desiredDownmix.lfeGain),
                        &newSwr
                    )
                    if buildRet >= 0, let createdSwr = newSwr {
                        lock.lock()
                        var oldSwr = resampler
                        resampler = createdSwr
                        appliedConfigVersion = targetConfigVersion
                        let channelChanged = (ringBuffer.channels != desiredChannels)
                        lock.unlock()
                        if oldSwr != nil {
                            swr_free(&oldSwr)
                        }
                        if channelChanged {
                            ringBuffer.requestFlush(epoch: expectedEpoch, activeChannels: desiredChannels)
                            ringBuffer.applyFlush(targetPTS: runningPTS, epoch: expectedEpoch)
                        }
                    }
                }

                if needsFlush {
                    avcodec_flush_buffers(ctx)
                    if let swrForFlush {
                        ff_flush_resampler(swrForFlush)
                    }
                    runningPTS = targetPTSForFlush
                    ringBuffer.applyFlush(targetPTS: targetPTSForFlush, epoch: expectedEpoch)
                }

                let sendRet = avcodec_send_packet(ctx, packetBox.pointer)
                if sendRet < 0 && ff_is_eagain(sendRet) == 0 {
                    continue
                }

                receiveAvailableFrames(
                    ctx: ctx,
                    frame: frame,
                    scratch: &scratch,
                    expectedEpoch: expectedEpoch,
                    runningPTS: &runningPTS
                )
            }
        }
    }

    private func drainDecoderOnEOF(
        using frame: UnsafeMutablePointer<AVFrame>,
        scratch: inout [Float],
        runningPTS: inout TimeInterval,
        expectedEpoch: UInt64
    ) {
        lock.lock()
        guard !shouldStop, expectedEpoch == activeEpoch, let ctx = codecContext, let swr = resampler else {
            lock.unlock()
            return
        }
        let needsFlush = (flushedCodecEpoch != expectedEpoch)
        if needsFlush {
            flushedCodecEpoch = expectedEpoch
        }
        let targetPTSForFlush = discardUntilPTS ?? 0.0
        lock.unlock()

        if needsFlush {
            avcodec_flush_buffers(ctx)
            ff_flush_resampler(swr)
            runningPTS = targetPTSForFlush
            ringBuffer.applyFlush(targetPTS: targetPTSForFlush, epoch: expectedEpoch)
            return
        }

        _ = avcodec_send_packet(ctx, nil)
        receiveAvailableFrames(
            ctx: ctx,
            frame: frame,
            scratch: &scratch,
            expectedEpoch: expectedEpoch,
            runningPTS: &runningPTS
        )

        while true {
            lock.lock()
            let stopOrEpochChanged = shouldStop || activeEpoch != expectedEpoch
            let discardThreshold = discardUntilPTS
            lock.unlock()
            if stopOrEpochChanged { return }
            if let discardThreshold, runningPTS < discardThreshold - 0.025 {
                ff_flush_resampler(swr)
                return
            }

            let chCount = max(2, ringBuffer.channels)
            let maxOutFrames = max(scratch.count / chCount, 4096)
            var producedFrames: Int32 = 0
            let convRet = scratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return ff_resample_to_interleaved_float(
                    swr,
                    nil,
                    base,
                    Int32(maxOutFrames),
                    &producedFrames
                )
            }
            guard convRet >= 0, producedFrames > 0 else { break }

            let startPTS = runningPTS
            runningPTS += Double(producedFrames) / Double(outputSampleRate)
            pushWithBackpressure(
                samples: scratch,
                frameCount: Int(producedFrames),
                startPTS: startPTS,
                epoch: expectedEpoch
            )
        }
    }

    private func receiveAvailableFrames(
        ctx: UnsafeMutablePointer<AVCodecContext>,
        frame: UnsafeMutablePointer<AVFrame>,
        scratch: inout [Float],
        expectedEpoch: UInt64,
        runningPTS: inout TimeInterval
    ) {
        while true {
            lock.lock()
            guard !shouldStop, expectedEpoch == activeEpoch, let swr = resampler else {
                lock.unlock()
                break
            }
            lock.unlock()

            let recvRet = avcodec_receive_frame(ctx, frame)
            if ff_is_eagain(recvRet) != 0 || ff_is_eof(recvRet) != 0 || recvRet < 0 {
                break
            }

            let rawPTS = frame.pointee.best_effort_timestamp != ff_nopts_value()
                ? frame.pointee.best_effort_timestamp
                : frame.pointee.pts

            let framePTS: TimeInterval
            if rawPTS != ff_nopts_value() {
                framePTS = max(0.0, Double(rawPTS) * streamTimeBase)
            } else {
                framePTS = runningPTS
            }

            let estSampleRate = max(8_000, Int(frame.pointee.sample_rate > 0 ? frame.pointee.sample_rate : Int32(outputSampleRate)))
            let estDuration = Double(max(0, Int(frame.pointee.nb_samples))) / Double(estSampleRate)
            runningPTS = framePTS + estDuration

            lock.lock()
            let discardThresholdBeforeResample = discardUntilPTS
            lock.unlock()
            if let threshold = discardThresholdBeforeResample, framePTS + estDuration < threshold - 0.025 {
                // Skip swr_convert resampling work for pre-roll audio well ahead of seek target.
                av_frame_unref(frame)
                continue
            }

            let chCount = max(2, ringBuffer.channels)
            let maxOutFrames = max(Int(swr_get_out_samples(swr, frame.pointee.nb_samples)), 4096)
            if scratch.count < maxOutFrames * chCount {
                scratch = [Float](repeating: 0, count: maxOutFrames * chCount)
            }

            var producedFrames: Int32 = 0
            let convRet = scratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return ff_resample_to_interleaved_float(
                    swr,
                    frame,
                    base,
                    Int32(maxOutFrames),
                    &producedFrames
                )
            }
            av_frame_unref(frame)

            guard convRet >= 0, producedFrames > 0 else { continue }

            let chunkDuration = Double(producedFrames) / Double(outputSampleRate)
            let chunkEndPTS = framePTS + chunkDuration
            runningPTS = chunkEndPTS

            lock.lock()
            let discardThreshold = discardUntilPTS
            if let threshold = discardThreshold, chunkEndPTS < threshold - 0.015 {
                lock.unlock()
                continue
            } else if discardThreshold != nil {
                discardUntilPTS = nil
            }
            lock.unlock()

            pushWithBackpressure(
                samples: scratch,
                frameCount: Int(producedFrames),
                startPTS: framePTS,
                epoch: expectedEpoch
            )
        }
    }

    private func pushWithBackpressure(
        samples: [Float],
        frameCount: Int,
        startPTS: TimeInterval,
        epoch: UInt64
    ) {
        var offsetFrames = 0
        while offsetFrames < frameCount {
            lock.lock()
            let stopOrFlushed = shouldStop || activeEpoch != epoch
            lock.unlock()
            if stopOrFlushed { return }

            let chCount = max(2, ringBuffer.channels)
            let remaining = frameCount - offsetFrames
            let chunkStartPTS = startPTS + Double(offsetFrames) / Double(outputSampleRate)
            let written = samples.withUnsafeBufferPointer { buf -> Int in
                guard let base = buf.baseAddress else { return 0 }
                return ringBuffer.write(
                    samples: base.advanced(by: offsetFrames * chCount),
                    frameCount: remaining,
                    chunkStartPTS: chunkStartPTS,
                    epoch: epoch
                )
            }
            offsetFrames += written
            if offsetFrames < frameCount {
                backpressureCondition.lock()
                lock.lock()
                let aborted = shouldStop || activeEpoch != epoch
                lock.unlock()
                if !aborted {
                    _ = backpressureCondition.wait(until: Date(timeIntervalSinceNow: 0.005))
                }
                backpressureCondition.unlock()
            }
        }
    }
}
