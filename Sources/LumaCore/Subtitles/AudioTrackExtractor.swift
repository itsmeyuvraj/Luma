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
        case .openFailed(let msg): return "Couldn't read sound from this file: \(msg)"
        case .noAudioStream: return "This video doesn't have a sound track."
        case .writerInitFailed(let msg): return "Couldn't prepare temporary sound file: \(msg)"
        case .cancelled: return "Sound reading was cancelled."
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

        do {
            while true {
                if Task.isCancelled {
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
        } catch {
            try? FileManager.default.removeItem(at: outURL)
            throw error
        }
    }

    /// Streams downsampled 8kHz mono audio in background bursts to build a ~1,000-bucket RMS amplitude
    /// envelope and silence intervals with minimal RAM footprint (`< 10 MB`).
    public static func extractWaveformAndSilences(
        from mediaURL: URL,
        preferredStreamIndex: Int32 = -1,
        targetBuckets: Int = 1_000,
        silenceThresholdDB: Float = -42.0,
        minSilenceDuration: TimeInterval = 1.2
    ) throws -> AudioWaveformEnvelope {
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

        // Discard video & subtitle streams so demuxing scans audio at multi-gigabyte-per-second disk speed.
        ff_set_non_subtitle_streams_discard(ctx, targetStreamIdx)

        let analysisRate: Int32 = 8_000
        var swr: OpaquePointer?
        let swrRet = ff_create_mono_float_resampler(openedDec, analysisRate, &swr)
        guard swrRet >= 0, let createdSwr = swr else {
            throw AudioExtractionError.openFailed(ffmpegErrorString(swrRet))
        }
        defer { swr_free(&swr) }

        let streamDur = ff_rational_to_double(stream.pointee.time_base) * Double(max(0, stream.pointee.duration))
        let containerDur = ctx.pointee.duration > 0 ? Double(ctx.pointee.duration) / Double(ff_time_base()) : 0.0
        let estDuration = max(streamDur, containerDur)

        // Accumulate fine 100ms sub-window energy bins so silence intervals work identically even for long/short files.
        let subWindowSec: TimeInterval = 0.1
        var fineRMS: [Float] = []
        fineRMS.reserveCapacity(max(64, Int(ceil(estDuration / subWindowSec))))

        let samplesPerSubWindow = Int(Double(analysisRate) * subWindowSec)
        var windowSumSq: Double = 0
        var windowCount: Int = 0

        func ingestMonoSamples(_ ptr: UnsafePointer<Float>, count: Int) {
            for i in 0..<count {
                let s = Double(ptr[i])
                windowSumSq += s * s
                windowCount += 1
                if windowCount >= samplesPerSubWindow {
                    let rms = Float(sqrt(windowSumSq / Double(windowCount)))
                    fineRMS.append(rms)
                    windowSumSq = 0
                    windowCount = 0
                }
            }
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

        var scratch = [Float](repeating: 0, count: 16_384)
        func decodeAndIngest(_ avFrame: UnsafeMutablePointer<AVFrame>?) {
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
            scratch.withUnsafeBufferPointer { buf in
                if let base = buf.baseAddress {
                    ingestMonoSamples(base, count: Int(produced))
                }
            }
        }

        while true {
            if Task.isCancelled {
                throw AudioExtractionError.cancelled
            }
            let readRet = av_read_frame(ctx, pkt)
            if readRet < 0 { break }
            defer { av_packet_unref(pkt) }
            guard pkt.pointee.stream_index == targetStreamIdx else { continue }

            if avcodec_send_packet(openedDec, pkt) >= 0 {
                while avcodec_receive_frame(openedDec, frame) >= 0 {
                    decodeAndIngest(frame)
                    av_frame_unref(frame)
                }
            }
        }

        _ = avcodec_send_packet(openedDec, nil)
        while avcodec_receive_frame(openedDec, frame) >= 0 {
            decodeAndIngest(frame)
            av_frame_unref(frame)
        }
        decodeAndIngest(nil)
        if windowCount > 0 {
            fineRMS.append(Float(sqrt(windowSumSq / Double(windowCount))))
        }

        let actualDuration = max(estDuration, Double(fineRMS.count) * subWindowSec)
        guard !fineRMS.isEmpty, actualDuration > 0 else {
            return AudioWaveformEnvelope(buckets: [], duration: actualDuration, silenceIntervals: [])
        }

        let silences = detectSilenceIntervals(
            fineRMS: fineRMS,
            windowDuration: subWindowSec,
            thresholdDB: silenceThresholdDB,
            minSilenceDuration: minSilenceDuration,
            speechPadding: 0.15
        )

        let bucketCount = max(32, min(targetBuckets, fineRMS.count))
        var buckets = [Float](repeating: 0, count: bucketCount)
        for b in 0..<bucketCount {
            let startIdx = (b * fineRMS.count) / bucketCount
            let endIdx = max(startIdx + 1, ((b + 1) * fineRMS.count) / bucketCount)
            var peak: Float = 0
            for idx in startIdx..<min(endIdx, fineRMS.count) {
                peak = max(peak, fineRMS[idx])
            }
            buckets[b] = peak
        }

        let maxPeak = max(0.001, buckets.max() ?? 1.0)
        for b in buckets.indices {
            // Slight logarithmic boost so dialogue dynamics read clearly along the machined timeline bar
            let norm = max(0.0, min(1.0, buckets[b] / maxPeak))
            buckets[b] = powf(norm, 0.65)
        }

        return AudioWaveformEnvelope(buckets: buckets, duration: actualDuration, silenceIntervals: silences)
    }

    /// Detects contiguous silence windows above `minSilenceDuration` below `thresholdDB`,
    /// shrinking each interval by `±speechPadding` (150ms) so speech onsets are never clipped.
    public static func detectSilenceIntervals(
        fineRMS: [Float],
        windowDuration: TimeInterval,
        thresholdDB: Float = -42.0,
        minSilenceDuration: TimeInterval = 1.2,
        speechPadding: TimeInterval = 0.15
    ) -> [SilenceInterval] {
        guard !fineRMS.isEmpty, windowDuration > 0 else { return [] }
        let linearThreshold = powf(10.0, thresholdDB / 20.0)
        var intervals: [SilenceInterval] = []
        var silentStartIdx: Int?

        func closeInterval(endIdx: Int) {
            guard let startIdx = silentStartIdx else { return }
            silentStartIdx = nil
            let rawStart = Double(startIdx) * windowDuration
            let rawEnd = Double(endIdx) * windowDuration
            guard rawEnd - rawStart >= minSilenceDuration else { return }
            let paddedStart = rawStart + speechPadding
            let paddedEnd = rawEnd - speechPadding
            if paddedEnd - paddedStart >= 0.4 {
                intervals.append(SilenceInterval(start: paddedStart, end: paddedEnd))
            }
        }

        for (i, rms) in fineRMS.enumerated() {
            if rms < linearThreshold {
                if silentStartIdx == nil { silentStartIdx = i }
            } else {
                closeInterval(endIdx: i)
            }
        }
        closeInterval(endIdx: fineRMS.count)
        return intervals
    }

    /// Returns a skippable chapter/opening segment `(targetTime, label)` when `currentTime` sits inside an Intro/Recap/Credits region.
    public static func detectIntroSkipWindow(
        chapters: [ChapterInfo],
        silenceIntervals: [SilenceInterval],
        currentTime: TimeInterval,
        duration: TimeInterval
    ) -> (targetTime: TimeInterval, label: String)? {
        let keywords = ["intro", "opening", "recap", "title sequence", "credits", "outro"]
        for ch in chapters {
            let lower = ch.title.lowercased()
            if keywords.contains(where: { lower.contains($0) }) {
                let end = ch.endTime > ch.startTime ? ch.endTime : min(duration, ch.startTime + 90.0)
                if currentTime >= max(0, ch.startTime) && currentTime < end - 3.0 && end > currentTime + 2.0 {
                    let isCredits = lower.contains("credit") || lower.contains("outro")
                    return (end, isCredits ? "Skip Credits" : "Skip Intro")
                }
            }
        }

        // Heuristic fallback for TV episodes (20–65m without chapter markers): early cold-open transition silence around 0:15–3:30.
        if duration >= 1200 && duration <= 4200 && currentTime >= 5 && currentTime <= 180 {
            if let transition = silenceIntervals.first(where: { $0.start >= currentTime + 10 && $0.start <= 190 && $0.duration >= 1.5 }) {
                let target = min(duration - 5, transition.end)
                if target - currentTime >= 25 && target - currentTime <= 115 {
                    return (target, "Skip Intro")
                }
            }
        }
        return nil
    }
}
