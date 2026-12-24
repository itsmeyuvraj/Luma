@preconcurrency import AVFoundation
import CFFmpeg
import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum ClipExportPreset: String, CaseIterable, Identifiable, Sendable {
    case losslessMP4 = "losslessMP4"
    case losslessMKV = "losslessMKV"
    case animatedGIF = "animatedGIF"
    case sdrH264MP4 = "sdrH264MP4"
    case sdrHEVCMP4 = "sdrHEVCMP4"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .losslessMP4: return "Lossless Stream Copy (.mp4)"
        case .losslessMKV: return "Lossless Stream Copy (.mkv)"
        case .animatedGIF: return "Animated GIF (Metal Tone-Mapped)"
        case .sdrH264MP4: return "HDR -> SDR Shareable (.mp4 H.264)"
        case .sdrHEVCMP4: return "HDR -> SDR Compact (.mp4 HEVC)"
        }
    }

    public var fileExtension: String {
        switch self {
        case .losslessMKV: return "mkv"
        case .animatedGIF: return "gif"
        case .losslessMP4, .sdrH264MP4, .sdrHEVCMP4: return "mp4"
        }
    }
}

public struct ClipExportRequest: Sendable {
    public let sourceURL: URL
    public let outputURL: URL
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let preset: ClipExportPreset
    public let maxHeight: Int
    public let gifFPS: Int
    public let burnInSubtitles: Bool
    public let audioStreamIndex: Int32
    public let subtitleCues: [SubtitleCue]
    public let secondarySubtitleCues: [SubtitleCue]
    public let subtitleDelay: TimeInterval
    public let subtitleFontStyle: SubtitleFontStyle
    public let subtitleBackgroundStyle: SubtitleBackgroundStyle
    public let cropRect: NormalizedCropRect

    public init(
        sourceURL: URL,
        outputURL: URL,
        startTime: TimeInterval,
        endTime: TimeInterval,
        preset: ClipExportPreset,
        maxHeight: Int = 720,
        gifFPS: Int = 15,
        burnInSubtitles: Bool = true,
        audioStreamIndex: Int32 = -1,
        subtitleCues: [SubtitleCue] = [],
        secondarySubtitleCues: [SubtitleCue] = [],
        subtitleDelay: TimeInterval = 0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        cropRect: NormalizedCropRect = .full
    ) {
        self.sourceURL = sourceURL
        self.outputURL = outputURL
        self.startTime = max(0, startTime)
        self.endTime = max(self.startTime + 0.1, endTime)
        self.preset = preset
        self.maxHeight = maxHeight <= 0 ? 0 : max(240, maxHeight)
        self.gifFPS = max(4, min(30, gifFPS))
        self.burnInSubtitles = burnInSubtitles
        self.audioStreamIndex = audioStreamIndex
        self.subtitleCues = subtitleCues
        self.secondarySubtitleCues = secondarySubtitleCues
        self.subtitleDelay = subtitleDelay
        self.subtitleFontStyle = subtitleFontStyle
        self.subtitleBackgroundStyle = subtitleBackgroundStyle
        self.cropRect = cropRect
    }
}

public enum ClipExportError: Error, LocalizedError {
    case invalidRange
    case openFailed(String)
    case exportFailed(String)
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .invalidRange: return "Invalid export start/end range."
        case .openFailed(let m): return "Failed to open source media: \(m)"
        case .exportFailed(let m): return "Clip export failed: \(m)"
        case .cancelled: return "Clip export was cancelled."
        }
    }
}

/// Converts marked A–B loops into <1s lossless container copies, Metal tone-mapped Animated GIFs,
/// or BT.709 HDR->SDR MP4 clips via VideoToolbox/AVAssetWriter + FFmpeg 9.1.
public enum ClipExporter {
    public static func defaultExportURL(
        for sourceURL: URL,
        preset: ClipExportPreset,
        startTime: TimeInterval,
        endTime: TimeInterval,
        directory: URL? = nil
    ) -> URL {
        let dir = directory
            ?? FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let rawStem = sourceURL.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "/", with: "-")
        let stem = rawStem.isEmpty ? "Luma_Clip" : rawStem
        let sTag = Int(startTime.rounded())
        let eTag = Int(endTime.rounded())
        let baseName = "\(stem)_\(sTag)s-\(eTag)s"
        let ext = preset.fileExtension

        var candidate = dir.appendingPathComponent(baseName).appendingPathExtension(ext)
        var counter = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = dir.appendingPathComponent("\(baseName)_\(counter)").appendingPathExtension(ext)
            counter += 1
        }
        return candidate
    }

    private final class AtomicCancelFlag: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<FFAtomicInt64>
        init() {
            ptr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
            ff_atomic_i64_init(ptr, 0)
        }
        func cancel() {
            ff_atomic_i64_store_release(ptr, 1)
        }
        var isCancelled: Bool {
            ff_atomic_i64_load_acquire(ptr) != 0
        }
        deinit {
            ptr.deallocate()
        }
    }

    public static func export(
        request: ClipExportRequest,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        guard request.endTime > request.startTime else {
            throw ClipExportError.invalidRange
        }

        try? FileManager.default.createDirectory(
            at: request.outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(at: request.outputURL)

        switch request.preset {
        case .losslessMP4, .losslessMKV:
            return try await exportLossless(request: request, onProgress: onProgress)
        case .animatedGIF:
            return try exportAnimatedGIF(request: request, onProgress: onProgress)
        case .sdrH264MP4, .sdrHEVCMP4:
            return try exportToneMappedMP4(request: request, onProgress: onProgress)
        }
    }

    // MARK: - Lossless Container Remux Copy

    private static func exportLossless(
        request: ClipExportRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        onProgress?(0.1)
        let inputPath = request.sourceURL.isFileURL ? request.sourceURL.path : request.sourceURL.absoluteString
        let cancelFlag = AtomicCancelFlag()

        return try await withTaskCancellationHandler {
            var errBuf = [CChar](repeating: 0, count: 256)
            let ret = inputPath.withCString { inPtr in
                request.outputURL.path.withCString { outPtr in
                    ff_export_lossless_clip(
                        inPtr,
                        outPtr,
                        request.startTime,
                        request.endTime,
                        cancelFlag.ptr,
                        &errBuf,
                        errBuf.count
                    )
                }
            }
            if Task.isCancelled || cancelFlag.isCancelled {
                try? FileManager.default.removeItem(at: request.outputURL)
                throw ClipExportError.cancelled
            }
            if ret < 0 {
                try? FileManager.default.removeItem(at: request.outputURL)
                let msg = stringFromCBuffer(errBuf)
                throw ClipExportError.exportFailed(msg.isEmpty ? ffmpegErrorString(ret) : msg)
            }
            onProgress?(1.0)
            return request.outputURL
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    // MARK: - Shared Tone-Mapped Video Frame Stepper

    private struct OpenedVideoReader {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        var decCtx: UnsafeMutablePointer<AVCodecContext>?
        let videoStreamIndex: Int32
        let stream: UnsafeMutablePointer<AVStream>
    }

    private static func iterateRenderedFrames(
        request: ClipExportRequest,
        stepSeconds: TimeInterval,
        renderer: MetalVideoRenderer,
        useBT709SRGB: Bool,
        onProgress: (@Sendable (Double) -> Void)?,
        onFrame: (_ cgImage: CGImage, _ ptsRelative: TimeInterval) throws -> Void
    ) throws -> (width: Int, height: Int, duration: TimeInterval) {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let inputPath = request.sourceURL.isFileURL ? request.sourceURL.path : request.sourceURL.absoluteString
        let openRet = inputPath.withCString { avformat_open_input(&fmtCtx, $0, nil, nil) }
        guard openRet >= 0, let ctx = fmtCtx else {
            throw ClipExportError.openFailed(ffmpegErrorString(openRet))
        }
        defer { avformat_close_input(&fmtCtx) }

        let probeRet = avformat_find_stream_info(ctx, nil)
        guard probeRet >= 0 else {
            throw ClipExportError.openFailed(ffmpegErrorString(probeRet))
        }

        let vidIdx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard vidIdx >= 0, let vStream = ctx.pointee.streams[Int(vidIdx)], let par = vStream.pointee.codecpar else {
            throw ClipExportError.openFailed("No video stream found")
        }

        ff_set_non_subtitle_streams_discard(ctx, vidIdx)

        var decCtx: UnsafeMutablePointer<AVCodecContext>?
        var isHW: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        guard ff_open_video_decoder(vStream, 1, &decCtx, &isHW, &errBuf, errBuf.count) >= 0,
              let openedDec = decCtx else {
            throw ClipExportError.openFailed(stringFromCBuffer(errBuf))
        }
        defer { avcodec_free_context(&decCtx) }

        let srcW = max(16, Int(Double(max(16, Int(par.pointee.width))) * Double(request.cropRect.width)))
        let srcH = max(16, Int(Double(max(16, Int(par.pointee.height))) * Double(request.cropRect.height)))
        let scaleFactor = request.maxHeight > 0 ? min(1.0, Double(request.maxHeight) / Double(srcH)) : 1.0
        let outW = max(16, (Int((Double(srcW) * scaleFactor).rounded()) / 2) * 2)
        let outH = max(16, (Int((Double(srcH) * scaleFactor).rounded()) / 2) * 2)
        let targetSize = CGSize(width: outW, height: outH)

        let seekUS = Int64(max(0.0, request.startTime - 0.5) * Double(ff_time_base()))
        if seekUS > 0 {
            av_seek_frame(ctx, -1, seekUS, ff_seek_flag_backward())
            avcodec_flush_buffers(openedDec)
        }

        guard let pkt = av_packet_alloc(), let frame = av_frame_alloc() else {
            throw ClipExportError.exportFailed("Memory allocation failed")
        }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_packet_free(&p)
            av_frame_free(&f)
        }

        let streamTB = max(1e-6, ff_rational_to_double(vStream.pointee.time_base))
        let streamDoVi = UInt8(max(0, ff_stream_dovi_profile(vStream)))
        let totalSpan = max(0.1, request.endTime - request.startTime)
        var nextEmitPTS = request.startTime
        var emittedFrames = 0

        func activeCue(in cues: [SubtitleCue], at mediaTime: TimeInterval) -> SubtitleCue? {
            guard request.burnInSubtitles else { return nil }
            let q = mediaTime - request.subtitleDelay
            return cues.last(where: { q >= $0.startTime && q <= $0.endTime })
        }

        func handleDecodedFrame(_ avf: UnsafeMutablePointer<AVFrame>) throws -> Bool {
            defer { av_frame_unref(avf) }
            let rawPTS = avf.pointee.best_effort_timestamp != ff_nopts_value() ? avf.pointee.best_effort_timestamp : avf.pointee.pts
            let pts = rawPTS != ff_nopts_value() ? Double(rawPTS) * streamTB : nextEmitPTS
            if pts < nextEmitPTS - 0.002 {
                return true
            }
            if pts > request.endTime + 0.01 {
                return false
            }

            var ffMeta = FFColorMetadata()
            ff_extract_frame_color_metadata(avf, &ffMeta)
            let w = Int(avf.pointee.width)
            let h = Int(avf.pointee.height)
            let colorInfo = VideoColorInfo(ffmpeg: ffMeta, height: h, streamDoViProfile: streamDoVi)

            let decodedFrame: DecodedVideoFrame
            if let unmanaged = ff_frame_retain_cvpixelbuffer(avf) {
                decodedFrame = DecodedVideoFrame(
                    storage: .pixelBuffer(PixelBufferBox(unmanaged.takeRetainedValue())),
                    pts: pts,
                    duration: stepSeconds,
                    epoch: 1,
                    width: w,
                    height: h,
                    isHardware: true,
                    bitDepth: 10,
                    colorInfo: colorInfo
                )
            } else {
                let box = AVFrameBox(movingFrom: avf)
                decodedFrame = DecodedVideoFrame(
                    storage: .softwareFrame(box),
                    pts: pts,
                    duration: stepSeconds,
                    epoch: 1,
                    width: w,
                    height: h,
                    isHardware: false,
                    bitDepth: 8,
                    colorInfo: colorInfo
                )
            }

            let primarySub = activeCue(in: request.subtitleCues, at: pts)
            let secondarySub = activeCue(in: request.secondarySubtitleCues, at: pts)
            try autoreleasepool {
                guard let cgImg = renderer.renderToCGImage(
                    frame: decodedFrame,
                    subtitleCue: primarySub,
                    secondarySubtitleCue: secondarySub,
                    targetSize: targetSize,
                    edrHeadroom: 1.0,
                    scalingMode: .lanczos3,
                    aspectRatioMode: .original,
                    subtitleScale: 1.0,
                    subtitleFontStyle: request.subtitleFontStyle,
                    subtitleBackgroundStyle: request.subtitleBackgroundStyle,
                    enhancements: .default,
                    cropRect: request.cropRect,
                    useBT709SRGB: useBT709SRGB
                ) else {
                    return
                }

                try onFrame(cgImg, max(0, pts - request.startTime))
                emittedFrames += 1
                nextEmitPTS = pts + stepSeconds
                onProgress?(min(0.92, max(0.02, (pts - request.startTime) / totalSpan)))
            }
            return true
        }

        outerLoop: while true {
            if Task.isCancelled {
                throw ClipExportError.cancelled
            }
            let r = av_read_frame(ctx, pkt)
            if r < 0 { break }
            defer { av_packet_unref(pkt) }
            guard pkt.pointee.stream_index == vidIdx else { continue }

            if avcodec_send_packet(openedDec, pkt) >= 0 {
                while avcodec_receive_frame(openedDec, frame) >= 0 {
                    let keepGoing = try handleDecodedFrame(frame)
                    if !keepGoing { break outerLoop }
                }
            }
        }

        _ = avcodec_send_packet(openedDec, nil)
        while avcodec_receive_frame(openedDec, frame) >= 0 {
            if !(try handleDecodedFrame(frame)) { break }
        }

        guard emittedFrames > 0 else {
            throw ClipExportError.exportFailed("No video frames found in selected range.")
        }
        return (outW, outH, totalSpan)
    }

    // MARK: - Animated GIF Export (ImageIO Quantized Palette)

    private static func exportAnimatedGIF(
        request: ClipExportRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) throws -> URL {
        guard let renderer = MetalVideoRenderer() else {
            throw ClipExportError.exportFailed("Metal device unavailable")
        }

        let step = 1.0 / Double(request.gifFPS)
        let estimatedCount = max(1, Int(ceil((request.endTime - request.startTime) / step)))
        guard let dest = CGImageDestinationCreateWithURL(
            request.outputURL as CFURL,
            UTType.gif.identifier as CFString,
            estimatedCount,
            nil
        ) else {
            throw ClipExportError.exportFailed("Failed to create GIF image destination")
        }

        let fileProperties = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ] as CFDictionary
        CGImageDestinationSetProperties(dest, fileProperties)

        let frameProperties = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: step]
        ] as CFDictionary

        var actualCount = 0
        do {
            _ = try iterateRenderedFrames(
                request: request,
                stepSeconds: step,
                renderer: renderer,
                useBT709SRGB: true,
                onProgress: onProgress
            ) { cgImage, _ in
                CGImageDestinationAddImage(dest, cgImage, frameProperties)
                actualCount += 1
            }
        } catch {
            try? FileManager.default.removeItem(at: request.outputURL)
            throw error
        }

        guard actualCount > 0, CGImageDestinationFinalize(dest) else {
            try? FileManager.default.removeItem(at: request.outputURL)
            throw ClipExportError.exportFailed("Failed to finalize animated GIF")
        }

        onProgress?(1.0)
        return request.outputURL
    }

    // MARK: - HDR -> SDR Tone-Mapped MP4 Export

    private static func exportToneMappedMP4(
        request: ClipExportRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) throws -> URL {
        guard let renderer = MetalVideoRenderer() else {
            throw ClipExportError.exportFailed("Metal device unavailable")
        }

        // Probe dimensions & source FPS cleanly before configuring AVAssetWriter.
        var probeCtx: UnsafeMutablePointer<AVFormatContext>?
        let inputPath = request.sourceURL.isFileURL ? request.sourceURL.path : request.sourceURL.absoluteString
        guard inputPath.withCString({ avformat_open_input(&probeCtx, $0, nil, nil) }) >= 0,
              let ctx = probeCtx else {
            throw ClipExportError.openFailed("Cannot open media file")
        }
        defer { avformat_close_input(&probeCtx) }
        guard avformat_find_stream_info(ctx, nil) >= 0 else {
            throw ClipExportError.openFailed("Cannot inspect media streams")
        }
        let vidIdx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard vidIdx >= 0, let vStream = ctx.pointee.streams[Int(vidIdx)], let vPar = vStream.pointee.codecpar else {
            throw ClipExportError.openFailed("No video stream found")
        }

        let avgFPS = ff_rational_to_double(vStream.pointee.avg_frame_rate)
        let rFPS = ff_rational_to_double(vStream.pointee.r_frame_rate)
        let sourceFPS = max(12.0, min(60.0, avgFPS > 0 ? avgFPS : (rFPS > 0 ? rFPS : 30.0)))
        let step = 1.0 / sourceFPS

        let croppedW = max(16.0, Double(max(16, Int(vPar.pointee.width))) * Double(request.cropRect.width))
        let croppedH = max(16.0, Double(max(16, Int(vPar.pointee.height))) * Double(request.cropRect.height))
        let scale = request.maxHeight > 0 ? min(1.0, Double(request.maxHeight) / croppedH) : 1.0
        let outW = max(16, (Int((croppedW * scale).rounded()) / 2) * 2)
        let outH = max(16, (Int((croppedH * scale).rounded()) / 2) * 2)

        let writer = try AVAssetWriter(outputURL: request.outputURL, fileType: .mp4)
        let codecType: AVVideoCodecType = (request.preset == .sdrHEVCMP4) ? .hevc : .h264
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codecType,
            AVVideoWidthKey: outW,
            AVVideoHeightKey: outH,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(2_000_000, outW * outH * 4),
                AVVideoExpectedSourceFrameRateKey: Int(sourceFPS.rounded())
            ],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
            ]
        ]

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: outW,
            kCVPixelBufferHeightKey as String: outH
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: videoInput, sourcePixelBufferAttributes: adaptorAttrs)
        guard writer.canAdd(videoInput) else {
            throw ClipExportError.exportFailed("AVAssetWriter rejected video configuration")
        }
        writer.add(videoInput)

        let audIdx = request.audioStreamIndex >= 0
            ? request.audioStreamIndex
            : av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, vidIdx, nil, 0)
        var audioInput: AVAssetWriterInput?
        if audIdx >= 0 {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: 2,
                AVSampleRateKey: 48_000,
                AVEncoderBitRateKey: 192_000
            ]
            let aIn = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            aIn.expectsMediaDataInRealTime = false
            if writer.canAdd(aIn) {
                writer.add(aIn)
                audioInput = aIn
            }
        }

        guard writer.startWriting() else {
            throw ClipExportError.exportFailed(writer.error?.localizedDescription ?? "Writer failed to start")
        }
        writer.startSession(atSourceTime: .zero)

        let exportCancelFlag = AtomicCancelFlag()
        let audioGroup = DispatchGroup()
        final class AudioErrorBox: @unchecked Sendable {
            private let lock = NSLock()
            var error: Error?
            func set(_ err: Error) {
                lock.lock()
                if error == nil { error = err }
                lock.unlock()
            }
        }
        let audioErrorBox = AudioErrorBox()

        if let aIn = audioInput, audIdx >= 0 {
            audioGroup.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    aIn.markAsFinished()
                    audioGroup.leave()
                }
                do {
                    try appendTrimmedStereoAudio(
                        from: request.sourceURL,
                        audioStreamIndex: audIdx,
                        startTime: request.startTime,
                        endTime: request.endTime,
                        cancelFlag: exportCancelFlag,
                        to: aIn
                    )
                } catch {
                    audioErrorBox.set(error)
                }
            }
        }

        do {
            _ = try iterateRenderedFrames(
                request: request,
                stepSeconds: step,
                renderer: renderer,
                useBT709SRGB: true,
                onProgress: onProgress
            ) { cgImage, relPTS in
                while !autoreleasepool(invoking: { videoInput.isReadyForMoreMediaData }) {
                    if Task.isCancelled || exportCancelFlag.isCancelled {
                        exportCancelFlag.cancel()
                        throw ClipExportError.cancelled
                    }
                    Thread.sleep(forTimeInterval: 0.003)
                }
                guard let pb = makeBGRAPixelBuffer(from: cgImage, width: outW, height: outH) else {
                    return
                }
                let cmPTS = CMTime(seconds: max(0, relPTS), preferredTimescale: 600)
                adaptor.append(pb, withPresentationTime: cmPTS)
            }

            videoInput.markAsFinished()
            audioGroup.wait()
            if let audioErr = audioErrorBox.error {
                throw audioErr
            }
        } catch {
            exportCancelFlag.cancel()
            audioGroup.wait()
            writer.cancelWriting()
            try? FileManager.default.removeItem(at: request.outputURL)
            throw error
        }

        let finishSem = DispatchSemaphore(value: 0)
        writer.finishWriting { finishSem.signal() }
        finishSem.wait()

        if writer.status != .completed {
            try? FileManager.default.removeItem(at: request.outputURL)
            throw ClipExportError.exportFailed(writer.error?.localizedDescription ?? "Writer finalization failed")
        }

        onProgress?(1.0)
        return request.outputURL
    }

    private static func makeBGRAPixelBuffer(from image: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        var pbOut: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs, &pbOut) == kCVReturnSuccess,
              let pb = pbOut else {
            return nil
        }
        guard CVPixelBufferLockBaseAddress(pb, []) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        guard let base = CVPixelBufferGetBaseAddress(pb),
              let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: base,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pb),
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return pb
    }

    private static func appendTrimmedStereoAudio(
        from sourceURL: URL,
        audioStreamIndex: Int32,
        startTime: TimeInterval,
        endTime: TimeInterval,
        cancelFlag: AtomicCancelFlag,
        to audioInput: AVAssetWriterInput
    ) throws {
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let path = sourceURL.isFileURL ? sourceURL.path : sourceURL.absoluteString
        guard path.withCString({ avformat_open_input(&fmtCtx, $0, nil, nil) }) >= 0, let ctx = fmtCtx else { return }
        defer { avformat_close_input(&fmtCtx) }
        guard avformat_find_stream_info(ctx, nil) >= 0,
              UInt32(audioStreamIndex) < ctx.pointee.nb_streams,
              let aStream = ctx.pointee.streams[Int(audioStreamIndex)] else { return }

        ff_set_non_subtitle_streams_discard(ctx, audioStreamIndex)
        var decCtx: UnsafeMutablePointer<AVCodecContext>?
        var errBuf = [CChar](repeating: 0, count: 256)
        guard ff_open_audio_decoder(aStream, &decCtx, &errBuf, errBuf.count) >= 0, let openedDec = decCtx else { return }
        defer { avcodec_free_context(&decCtx) }

        var swr: OpaquePointer?
        guard ff_create_stereo_float_resampler(openedDec, 48_000, &swr) >= 0, let createdSwr = swr else { return }
        defer { swr_free(&swr) }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var fmtDescOut: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &fmtDescOut
        ) == noErr, let fmtDesc = fmtDescOut else { return }

        let seekUS = Int64(max(0, startTime - 0.5) * Double(ff_time_base()))
        if seekUS > 0 {
            av_seek_frame(ctx, -1, seekUS, ff_seek_flag_backward())
            avcodec_flush_buffers(openedDec)
        }

        guard let pkt = av_packet_alloc(), let frame = av_frame_alloc() else { return }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_packet_free(&p)
            av_frame_free(&f)
        }

        let tb = max(1e-6, ff_rational_to_double(aStream.pointee.time_base))
        var scratch = [Float](repeating: 0, count: 16_384 * 2)
        var sampleCursor: Int64 = 0
        var lastAudioPTS = startTime

        func emitSamples(_ avf: UnsafeMutablePointer<AVFrame>?, pts: TimeInterval) throws -> Bool {
            if pts > endTime { return false }
            let inCount = avf?.pointee.nb_samples ?? 0
            let maxOut = max(Int(swr_get_out_samples(createdSwr, inCount)), 4096)
            if scratch.count < maxOut * 2 {
                scratch = [Float](repeating: 0, count: maxOut * 2)
            }
            var produced: Int32 = 0
            let ret = scratch.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return -1 }
                return ff_resample_to_interleaved_float(createdSwr, avf, base, Int32(maxOut), &produced)
            }
            guard ret >= 0, produced > 0 else { return true }
            if pts + Double(produced) / 48_000.0 < startTime {
                return true
            }

            while !autoreleasepool(invoking: { audioInput.isReadyForMoreMediaData }) {
                if cancelFlag.isCancelled { throw ClipExportError.cancelled }
                Thread.sleep(forTimeInterval: 0.003)
            }

            let count = Int(produced)
            let byteCount = count * 8
            var blockBufOut: CMBlockBuffer?
            guard CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: nil,
                blockLength: byteCount,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: 0,
                blockBufferOut: &blockBufOut
            ) == kCMBlockBufferNoErr, let blockBuf = blockBufOut else { return true }

            let copyStatus = scratch.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return OSStatus(-1) }
                return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: blockBuf, offsetIntoDestination: 0, dataLength: byteCount)
            }
            guard copyStatus == kCMBlockBufferNoErr else { return true }

            var sbufOut: CMSampleBuffer?
            let cmPTS = CMTime(value: sampleCursor, timescale: 48_000)
            guard CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                allocator: kCFAllocatorDefault,
                dataBuffer: blockBuf,
                formatDescription: fmtDesc,
                sampleCount: count,
                presentationTimeStamp: cmPTS,
                packetDescriptions: nil,
                sampleBufferOut: &sbufOut
            ) == noErr, let sbuf = sbufOut else { return true }

            if autoreleasepool(invoking: { audioInput.append(sbuf) }) {
                sampleCursor += Int64(count)
            }
            return true
        }

        outer: while true {
            if cancelFlag.isCancelled { throw ClipExportError.cancelled }
            let r = av_read_frame(ctx, pkt)
            if r < 0 { break }
            defer { av_packet_unref(pkt) }
            guard pkt.pointee.stream_index == audioStreamIndex else { continue }
            if avcodec_send_packet(openedDec, pkt) >= 0 {
                while avcodec_receive_frame(openedDec, frame) >= 0 {
                    let rawPTS = frame.pointee.best_effort_timestamp != ff_nopts_value() ? frame.pointee.best_effort_timestamp : frame.pointee.pts
                    let pts = rawPTS != ff_nopts_value() ? Double(rawPTS) * tb : lastAudioPTS
                    lastAudioPTS = pts
                    let ok = try emitSamples(frame, pts: pts)
                    av_frame_unref(frame)
                    if !ok { break outer }
                }
            }
        }
        _ = avcodec_send_packet(openedDec, nil)
        while avcodec_receive_frame(openedDec, frame) >= 0 {
            let rawPTS = frame.pointee.best_effort_timestamp != ff_nopts_value() ? frame.pointee.best_effort_timestamp : frame.pointee.pts
            let pts = rawPTS != ff_nopts_value() ? Double(rawPTS) * tb : lastAudioPTS
            lastAudioPTS = pts
            let ok = try emitSamples(frame, pts: pts)
            av_frame_unref(frame)
            if !ok { break }
        }
        _ = try emitSamples(nil, pts: lastAudioPTS)
    }
}
