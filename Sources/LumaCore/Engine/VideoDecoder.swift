import CFFmpeg
import CoreVideo
import Foundation

public final class VideoDecoder: @unchecked Sendable {
    private let lock = NSLock()
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var streamPointer: UnsafeMutablePointer<AVStream>?
    private var streamTimeBase: Double = 1.0 / 1000.0
    private var defaultFrameDuration: Double = 1.0 / 30.0
    private var isHardwareActive = false
    private var hasProducedFirstFrame = false

    private var activeEpoch: UInt64 = 0
    private var flushedCodecEpoch: UInt64 = 0
    private var discardUntilPTS: TimeInterval?
    private var discardTolerance: TimeInterval = 0.015
    private var notifyFirstPostSeekFrame = false

    private var decodeThread: Thread?
    private var loopFinishedSemaphore: DispatchSemaphore?
    private var shouldStop = false

    private let packetQueue: PacketQueue
    public let frameQueue: VideoFrameQueue

    public var onPostSeekFrameReady: (@Sendable (DecodedVideoFrame) -> Void)?
    public var onDecoderModeChanged: (@Sendable (Bool) -> Void)?

    public init(packetQueue: PacketQueue, frameQueue: VideoFrameQueue = VideoFrameQueue(capacity: 5)) {
        self.packetQueue = packetQueue
        self.frameQueue = frameQueue
    }

    deinit {
        stop()
    }

    public var usingHardwareDecode: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isHardwareActive
    }

    public func configure(stream: UnsafeMutablePointer<AVStream>, epoch: UInt64, allowHardware: Bool = true) throws {
        stop()

        var outCtx: UnsafeMutablePointer<AVCodecContext>?
        var isHW: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        let ret = ff_open_video_decoder(stream, allowHardware ? 1 : 0, &outCtx, &isHW, &errBuf, errBuf.count)
        guard ret >= 0, let openedCtx = outCtx else {
            throw DemuxerError.openFailed(stringFromCBuffer(errBuf))
        }

        let tb = ff_rational_to_double(stream.pointee.time_base)
        let avgFPS = ff_rational_to_double(stream.pointee.avg_frame_rate)
        let rFPS = ff_rational_to_double(stream.pointee.r_frame_rate)
        let fps = avgFPS > 0 ? avgFPS : (rFPS > 0 ? rFPS : 30.0)

        lock.lock()
        self.streamPointer = stream
        self.codecContext = openedCtx
        self.streamTimeBase = tb > 0 ? tb : (1.0 / 1000.0)
        self.defaultFrameDuration = 1.0 / max(1.0, fps)
        self.isHardwareActive = (isHW != 0)
        self.hasProducedFirstFrame = false
        self.activeEpoch = epoch
        self.flushedCodecEpoch = epoch
        self.discardUntilPTS = nil
        self.shouldStop = false
        lock.unlock()

        frameQueue.resetForReuse(newEpoch: epoch)
        onDecoderModeChanged?(isHW != 0)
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
        thread.name = "com.luma.videodecoder"
        thread.qualityOfService = .userInitiated
        decodeThread = thread
        thread.start()
    }

    public func flushForSeek(
        newEpoch: UInt64,
        discardUntil targetPTS: TimeInterval?,
        tolerance: TimeInterval = 0.015
    ) {
        lock.lock()
        activeEpoch = newEpoch
        discardUntilPTS = targetPTS
        discardTolerance = tolerance
        notifyFirstPostSeekFrame = true
        lock.unlock()
        frameQueue.flush(newEpoch: newEpoch)
    }

    /// Signals decoding shutdown without waiting for thread exit so sibling pipeline threads unwind in parallel.
    public func beginStop() {
        lock.lock()
        shouldStop = true
        let hasThread = (decodeThread != nil)
        lock.unlock()

        frameQueue.abort()
        if hasThread {
            packetQueue.abort()
        }
    }

    /// Waits for the decoder thread to finish and releases its codec context.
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
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        streamPointer = nil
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
                drainDecoder(using: frame)
                frameQueue.markEOF()
                packetQueue.waitAfterEOF(expectedEpoch: eofEpoch)

            case .packet(let packetBox):
                lock.lock()
                let expectedEpoch = activeEpoch
                let needsFlush = (flushedCodecEpoch != expectedEpoch)
                if needsFlush {
                    flushedCodecEpoch = expectedEpoch
                }
                let discardTarget = discardUntilPTS
                guard packetBox.epoch == expectedEpoch, let ctx = codecContext else {
                    lock.unlock()
                    continue
                }
                lock.unlock()

                if needsFlush {
                    avcodec_flush_buffers(ctx)
                }

                // Speed up far keyframe pre-roll on seek by skipping non-reference B-frames until within 0.45s of target.
                if let targetPTS = discardTarget {
                    let rawPktPTS = packetBox.pointer.pointee.pts != ff_nopts_value()
                        ? packetBox.pointer.pointee.pts
                        : packetBox.pointer.pointee.dts
                    if rawPktPTS != ff_nopts_value() {
                        let pktPTS = Double(rawPktPTS) * streamTimeBase
                        ctx.pointee.skip_frame = (targetPTS - pktPTS > 0.45) ? AVDISCARD_NONREF : AVDISCARD_DEFAULT
                    } else {
                        ctx.pointee.skip_frame = AVDISCARD_DEFAULT
                    }
                } else if ctx.pointee.skip_frame != AVDISCARD_DEFAULT {
                    ctx.pointee.skip_frame = AVDISCARD_DEFAULT
                }

                let sendRet = avcodec_send_packet(ctx, packetBox.pointer)
                if sendRet < 0 && ff_is_eagain(sendRet) == 0 {
                    if attemptSoftwareFallbackIfNeeded() {
                        lock.lock()
                        let retryCtx = codecContext
                        lock.unlock()
                        if let retryCtx {
                            _ = avcodec_send_packet(retryCtx, packetBox.pointer)
                        }
                    } else {
                        continue
                    }
                }

                receiveAvailableFrames(using: frame, epoch: expectedEpoch)
            }
        }
    }

    private func drainDecoder(using frame: UnsafeMutablePointer<AVFrame>) {
        lock.lock()
        guard let ctx = codecContext else {
            lock.unlock()
            return
        }
        let epoch = activeEpoch
        lock.unlock()

        ctx.pointee.skip_frame = AVDISCARD_DEFAULT
        _ = avcodec_send_packet(ctx, nil)
        receiveAvailableFrames(using: frame, epoch: epoch)
    }

    private func receiveAvailableFrames(using frame: UnsafeMutablePointer<AVFrame>, epoch: UInt64) {
        while true {
            lock.lock()
            guard !shouldStop, epoch == activeEpoch, let ctx = codecContext else {
                lock.unlock()
                return
            }
            lock.unlock()

            let recvRet = avcodec_receive_frame(ctx, frame)
            if ff_is_eagain(recvRet) != 0 || ff_is_eof(recvRet) != 0 {
                break
            }
            if recvRet < 0 {
                if attemptSoftwareFallbackIfNeeded() {
                    break
                }
                break
            }

            let (pts, duration) = extractFrameTiming(from: frame)

            lock.lock()
            if shouldStop || epoch != activeEpoch {
                lock.unlock()
                av_frame_unref(frame)
                return
            }
            hasProducedFirstFrame = true
            let discardThreshold = discardUntilPTS
            let tol = discardTolerance
            let shouldSkip = discardThreshold.map { pts + duration < $0 - tol } ?? false
            let needsPostSeekNotify = !shouldSkip && notifyFirstPostSeekFrame
            if !shouldSkip {
                discardUntilPTS = nil
                discardTolerance = 0.015
                notifyFirstPostSeekFrame = false
            }
            lock.unlock()

            if shouldSkip {
                // Skip CVPixelBuffer retain, side-data parsing, and frame box allocation on discarded pre-roll frames.
                av_frame_unref(frame)
                continue
            }

            if let decoded = buildDecodedVideoFrame(from: frame, epoch: epoch, pts: pts, duration: duration) {
                let pushed = frameQueue.push(decoded)
                if pushed && needsPostSeekNotify {
                    onPostSeekFrameReady?(decoded)
                }
            }
        }
    }

    private func attemptSoftwareFallbackIfNeeded() -> Bool {
        lock.lock()
        guard isHardwareActive, !hasProducedFirstFrame, let stream = streamPointer else {
            lock.unlock()
            return false
        }
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        var swCtx: UnsafeMutablePointer<AVCodecContext>?
        var isHW: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        let ret = ff_open_video_decoder(stream, 0, &swCtx, &isHW, &errBuf, errBuf.count)
        if ret >= 0, let opened = swCtx {
            codecContext = opened
            isHardwareActive = false
            lock.unlock()
            onDecoderModeChanged?(false)
            return true
        }
        lock.unlock()
        return false
    }

    private func extractFrameTiming(from frame: UnsafeMutablePointer<AVFrame>) -> (pts: TimeInterval, duration: TimeInterval) {
        let rawPTS = frame.pointee.best_effort_timestamp != ff_nopts_value()
            ? frame.pointee.best_effort_timestamp
            : frame.pointee.pts

        let pts: TimeInterval
        if rawPTS != ff_nopts_value() {
            pts = max(0.0, Double(rawPTS) * streamTimeBase)
        } else {
            pts = 0.0
        }

        let rawDur = frame.pointee.duration
        let duration = rawDur > 0 ? Double(rawDur) * streamTimeBase : defaultFrameDuration
        return (pts, duration)
    }

    private func buildDecodedVideoFrame(
        from frame: UnsafeMutablePointer<AVFrame>,
        epoch: UInt64,
        pts: TimeInterval,
        duration: TimeInterval
    ) -> DecodedVideoFrame? {
        defer { av_frame_unref(frame) }

        var ffMeta = FFColorMetadata()
        ff_extract_frame_color_metadata(frame, &ffMeta)
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        lock.lock()
        let streamPtr = self.streamPointer
        lock.unlock()
        let streamDoVi = streamPtr.map { UInt8(max(0, ff_stream_dovi_profile($0))) } ?? 0
        let colorInfo = VideoColorInfo(ffmpeg: ffMeta, height: height, streamDoViProfile: streamDoVi)

        if let unmanagedBuffer = ff_frame_retain_cvpixelbuffer(frame) {
            let cvBuffer = unmanagedBuffer.takeRetainedValue()
            let pixelFormat = CVPixelBufferGetPixelFormatType(cvBuffer)
            let is10Bit = (pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           pixelFormat == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            return DecodedVideoFrame(
                storage: .pixelBuffer(PixelBufferBox(cvBuffer)),
                pts: pts,
                duration: duration,
                epoch: epoch,
                width: width,
                height: height,
                isHardware: true,
                bitDepth: is10Bit ? 10 : 8,
                colorInfo: colorInfo
            )
        }

        // Software fallback path: move frame ownership cleanly without extra CPU plane copy.
        let pixFmt = AVPixelFormat(rawValue: frame.pointee.format)
        let desc = av_pix_fmt_desc_get(pixFmt)
        let bitDepth = desc != nil ? Int(desc!.pointee.comp.0.depth) : 8
        let frameBox = AVFrameBox(movingFrom: frame)
        return DecodedVideoFrame(
            storage: .softwareFrame(frameBox),
            pts: pts,
            duration: duration,
            epoch: epoch,
            width: width,
            height: height,
            isHardware: false,
            bitDepth: bitDepth,
            colorInfo: colorInfo
        )
    }
}
