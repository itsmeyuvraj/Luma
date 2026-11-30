@preconcurrency import AVFoundation
import CFFmpeg
import CoreMedia
import Foundation

public enum AudioExtractionError: Error, LocalizedError {
    case openFailed(String)
    case noAudioStream
    case writerInitFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Audio extraction failed: \(msg)"
        case .noAudioStream: return "No audio track found in media file."
        case .writerInitFailed(let msg): return "Failed to write temporary audio file: \(msg)"
        case .cancelled: return "Audio extraction cancelled."
        }
    }
}

/// Decodes and resamples any media audio track (MKV/MP4/AAC/Opus/DTS/AC3/FLAC) into 16kHz mono PCM
/// either as streaming real-time buffers or an on-disk audio file.
public enum AudioTrackExtractor {
    private struct OpenedAudioInput {
        let formatContext: UnsafeMutablePointer<AVFormatContext>
        let streamIndex: Int32
        let stream: UnsafeMutablePointer<AVStream>
        let codecContext: UnsafeMutablePointer<AVCodecContext>
    }

    private static func openAudioInput(from mediaURL: URL, preferredStreamIndex: Int32) throws -> OpenedAudioInput {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let inputPath = mediaURL.isFileURL ? mediaURL.path : mediaURL.absoluteString
        let openRet = inputPath.withCString { avformat_open_input(&fmtCtx, $0, nil, nil) }
        guard openRet >= 0, let ctx = fmtCtx else {
            throw AudioExtractionError.openFailed(ffmpegErrorString(openRet))
        }

        let probeRet = avformat_find_stream_info(ctx, nil)
        guard probeRet >= 0 else {
            avformat_close_input(&fmtCtx)
            throw AudioExtractionError.openFailed(ffmpegErrorString(probeRet))
        }

        let targetStreamIdx: Int32
        if preferredStreamIndex >= 0,
           UInt32(preferredStreamIndex) < ctx.pointee.nb_streams,
           ctx.pointee.streams[Int(preferredStreamIndex)]?.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_AUDIO {
            targetStreamIdx = preferredStreamIndex
        } else {
            targetStreamIdx = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, -1, nil, 0)
        }

        guard targetStreamIdx >= 0, let stream = ctx.pointee.streams[Int(targetStreamIdx)] else {
            avformat_close_input(&fmtCtx)
            throw AudioExtractionError.noAudioStream
        }

        var decCtx: UnsafeMutablePointer<AVCodecContext>?
        var errBuf = [CChar](repeating: 0, count: 256)
        let decRet = ff_open_audio_decoder(stream, &decCtx, &errBuf, errBuf.count)
        guard decRet >= 0, let openedDec = decCtx else {
            avformat_close_input(&fmtCtx)
            throw AudioExtractionError.openFailed(stringFromCBuffer(errBuf))
        }

        return OpenedAudioInput(
            formatContext: ctx,
            streamIndex: targetStreamIdx,
            stream: stream,
            codecContext: openedDec
        )
    }

    /// Streams 250ms 16kHz mono Int16 PCM buffers starting directly from `startSeconds` with exact monotonic CMTime timestamps.
    public static func streamMono16kS16Buffers(
        from mediaURL: URL,
        preferredStreamIndex: Int32 = -1,
        startSeconds: TimeInterval = 0,
        targetFormat: AVAudioFormat? = nil,
        maxAheadSeconds: (@Sendable () -> TimeInterval?)? = nil,
        onBuffer: @Sendable (AVAudioPCMBuffer, CMTime) -> Bool
    ) throws {
        let input = try openAudioInput(from: mediaURL, preferredStreamIndex: preferredStreamIndex)
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>? = input.formatContext
        var decCtx: UnsafeMutablePointer<AVCodecContext>? = input.codecContext
        defer {
            avcodec_free_context(&decCtx)
            avformat_close_input(&fmtCtx)
        }
        let ctx = input.formatContext
        let targetStreamIdx = input.streamIndex
        let stream = input.stream
        let openedDec = input.codecContext

        let outRate = Int32(targetFormat?.sampleRate ?? 16_000)
        var swr: OpaquePointer?
        let swrRet = ff_create_mono_s16_resampler(openedDec, outRate, &swr)
        guard swrRet >= 0, let createdSwr = swr else {
            throw AudioExtractionError.openFailed(ffmpegErrorString(swrRet))
        }
        defer { swr_free(&swr) }

        let pcmFormat: AVAudioFormat
        if let tf = targetFormat,
           tf.commonFormat == .pcmFormatInt16,
           tf.channelCount == 1 {
            pcmFormat = tf
        } else if let fallback = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(outRate),
            channels: 1,
            interleaved: false
        ) {
            pcmFormat = fallback
        } else {
            throw AudioExtractionError.writerInitFailed("Unable to create 16kHz Int16 AVAudioFormat")
        }

        if startSeconds > 0.25 {
            let seekTarget = Int64(max(0.0, startSeconds - 0.5) * Double(ff_time_base()))
            av_seek_frame(ctx, -1, seekTarget, ff_seek_flag_backward())
            avcodec_flush_buffers(openedDec)
        }

        guard let pkt = av_packet_alloc(), let frame = av_frame_alloc() else {
            throw AudioExtractionError.openFailed("Memory allocation failed")
        }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_packet_free(&p)
            av_frame_free(&f)
        }

        let streamTB = ff_rational_to_double(stream.pointee.time_base)
        let chunkSize = 4096 // ~256ms at 16kHz for rapid real-time streaming updates
        var pendingSamples: [Int16] = []
        pendingSamples.reserveCapacity(chunkSize * 2)
        var scratch = [Int16](repeating: 0, count: 16_384)
        var sampleCursor: Int64?

        func emitChunk(_ samples: ArraySlice<Int16>) -> Bool {
            guard !samples.isEmpty, let cursor = sampleCursor else { return true }
            let count = samples.count
            guard let buf = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(count)),
                  let ch0 = buf.int16ChannelData?[0] else {
                return false
            }
            buf.frameLength = AVAudioFrameCount(count)
            samples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    ch0.update(from: base, count: count)
                }
            }
            let cmTime = CMTime(value: cursor, timescale: CMTimeScale(outRate))
            sampleCursor = cursor + Int64(count)
            return onBuffer(buf, cmTime)
        }

        func drainPending(flushPartial: Bool) -> Bool {
            while pendingSamples.count >= chunkSize {
                if !emitChunk(pendingSamples[0..<chunkSize]) { return false }
                pendingSamples.removeFirst(chunkSize)
            }
            if flushPartial && !pendingSamples.isEmpty {
                let ok = emitChunk(pendingSamples[0..<pendingSamples.count])
                pendingSamples.removeAll()
                return ok
            }
            return true
        }

        func processDecodedFrame(_ avFrame: UnsafeMutablePointer<AVFrame>?, ptsSeconds: TimeInterval?) -> Bool {
            if let pts = ptsSeconds {
                let targetSample = Int64((max(0.0, pts) * Double(outRate)).rounded())
                if sampleCursor == nil {
                    sampleCursor = targetSample
                } else if let cur = sampleCursor, targetSample > cur + Int64(outRate / 2), pendingSamples.isEmpty {
                    // Advance monotonically across audio timeline gaps without overlapping prior buffers.
                    sampleCursor = targetSample
                }
            } else if sampleCursor == nil {
                sampleCursor = Int64((max(0.0, startSeconds) * Double(outRate)).rounded())
            }

            let inCount = avFrame?.pointee.nb_samples ?? 0
            let maxOut = max(Int(swr_get_out_samples(createdSwr, inCount)), 4096)
            if scratch.count < maxOut {
                scratch = [Int16](repeating: 0, count: maxOut)
            }
            var produced: Int32 = 0
            let convRet = scratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return ff_resample_to_mono_s16(createdSwr, avFrame, base, Int32(maxOut), &produced)
            }
            guard convRet >= 0, produced > 0 else { return true }

            pendingSamples.append(contentsOf: scratch[0..<Int(produced)])
            return drainPending(flushPartial: false)
        }

        while true {
            if Task.isCancelled {
                throw AudioExtractionError.cancelled
            }

            // Throttle smoothly once we have built sufficient real-time lookahead ahead of playback.
            while let maxAllowedPTS = maxAheadSeconds?(),
                  let curSample = sampleCursor,
                  Double(curSample) / Double(outRate) > maxAllowedPTS {
                if Task.isCancelled { throw AudioExtractionError.cancelled }
                Thread.sleep(forTimeInterval: 0.04)
            }

            let readRet = av_read_frame(ctx, pkt)
            if readRet < 0 { break }
            defer { av_packet_unref(pkt) }

            guard pkt.pointee.stream_index == targetStreamIdx else { continue }

            if avcodec_send_packet(openedDec, pkt) >= 0 {
                while avcodec_receive_frame(openedDec, frame) >= 0 {
                    let rawPTS = frame.pointee.best_effort_timestamp != ff_nopts_value()
                        ? frame.pointee.best_effort_timestamp
                        : frame.pointee.pts
                    let ptsSec = rawPTS != ff_nopts_value() ? Double(rawPTS) * streamTB : nil
                    let keepGoing = processDecodedFrame(frame, ptsSeconds: ptsSec)
                    av_frame_unref(frame)
                    if !keepGoing { return }
                }
            }
        }

        _ = avcodec_send_packet(openedDec, nil)
        while avcodec_receive_frame(openedDec, frame) >= 0 {
            let keepGoing = processDecodedFrame(frame, ptsSeconds: nil)
            av_frame_unref(frame)
            if !keepGoing { return }
        }
        _ = processDecodedFrame(nil, ptsSeconds: nil)
        _ = drainPending(flushPartial: true)
    }

    public static func extractMono16kAudio(
        from mediaURL: URL,
        preferredStreamIndex: Int32 = -1,
        progressHandler: (@Sendable (Double) -> Void)? = nil
    ) throws -> URL {
        let input = try openAudioInput(from: mediaURL, preferredStreamIndex: preferredStreamIndex)
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>? = input.formatContext
        var decCtx: UnsafeMutablePointer<AVCodecContext>? = input.codecContext
        defer {
            avcodec_free_context(&decCtx)
            avformat_close_input(&fmtCtx)
        }
        let ctx = input.formatContext
        let targetStreamIdx = input.streamIndex
        let stream = input.stream
        let openedDec = input.codecContext

        var swr: OpaquePointer?
        let sampleRate: Int32 = 16_000
        let swrRet = ff_create_mono_float_resampler(openedDec, sampleRate, &swr)
        guard swrRet >= 0, let createdSwr = swr else {
            throw AudioExtractionError.openFailed(ffmpegErrorString(swrRet))
        }
        defer { swr_free(&swr) }

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_speech_\(UUID().uuidString).caf")

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]

        let audioFile: AVAudioFile
        do {
            audioFile = try AVAudioFile(forWriting: outURL, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch {
            throw AudioExtractionError.writerInitFailed(error.localizedDescription)
        }

        guard let pkt = av_packet_alloc(), let frame = av_frame_alloc() else {
            throw AudioExtractionError.openFailed("Memory allocation failed")
        }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_packet_free(&p)
            av_frame_free(&f)
        }

        let totalDuration = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(ff_time_base()) : 0.0
        let streamTB = ff_rational_to_double(stream.pointee.time_base)
        var scratch = [Float](repeating: 0, count: 16_384)
        var lastReportedProgress = -0.05

        func writeConvertedFrame(_ avFrame: UnsafeMutablePointer<AVFrame>?) throws {
            let inCount = avFrame?.pointee.nb_samples ?? 0
            let maxOut = max(Int(swr_get_out_samples(createdSwr, inCount)), 4096)
            if scratch.count < maxOut {
                scratch = [Float](repeating: 0, count: maxOut)
            }
            var produced: Int32 = 0
            let convRet = scratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return ff_resample_to_interleaved_float(createdSwr, avFrame, base, Int32(maxOut), &produced)
            }
            guard convRet >= 0, produced > 0 else { return }

            let format = audioFile.processingFormat
            guard let pcmBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(produced)),
                  let ch0 = pcmBuf.floatChannelData?[0] else {
                return
            }
            pcmBuf.frameLength = AVAudioFrameCount(produced)
            scratch.withUnsafeBufferPointer { src in
                if let srcBase = src.baseAddress {
                    ch0.update(from: srcBase, count: Int(produced))
                }
            }
            try audioFile.write(from: pcmBuf)
        }

        while true {
            if Task.isCancelled {
                try? FileManager.default.removeItem(at: outURL)
                throw AudioExtractionError.cancelled
            }
            let readRet = av_read_frame(ctx, pkt)
            if readRet < 0 { break }
            defer { av_packet_unref(pkt) }

            guard pkt.pointee.stream_index == targetStreamIdx else { continue }

            if totalDuration > 0, pkt.pointee.pts != ff_nopts_value() {
                let t = Double(pkt.pointee.pts) * streamTB
                let pct = min(1.0, max(0.0, t / totalDuration))
                if pct - lastReportedProgress >= 0.05 {
                    lastReportedProgress = pct
                    progressHandler?(pct)
                }
            }

            if avcodec_send_packet(openedDec, pkt) >= 0 {
                while avcodec_receive_frame(openedDec, frame) >= 0 {
                    try writeConvertedFrame(frame)
                    av_frame_unref(frame)
                }
            }
        }

        _ = avcodec_send_packet(openedDec, nil)
        while avcodec_receive_frame(openedDec, frame) >= 0 {
            try writeConvertedFrame(frame)
            av_frame_unref(frame)
        }
        try writeConvertedFrame(nil)

        progressHandler?(1.0)
        return outURL
    }
}
