import AppKit
import CFFmpeg
import CoreGraphics
import Foundation

/// Lightweight keyframe thumbnail decoder with coalescing background requests and bucketed LRU cache.
public final class ThumbnailGenerator: @unchecked Sendable {
    private let stateLock = NSLock()
    private let workerQueue = DispatchQueue(label: "com.luma.thumbnails", qos: .utility)

    private var formatContext: UnsafeMutablePointer<AVFormatContext>?
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var swsContext: UnsafeMutablePointer<SwsContext>?
    private var videoStreamIndex: Int32 = -1
    private var streamTimeBase: Double = 1.0 / 1000.0
    private var thumbWidth: Int = 240
    private var thumbHeight: Int = 135

    private var cache: [Int: NSImage] = [:]
    private var cacheOrder: [Int] = []
    private let maxCacheEntries = 64
    private let bucketSeconds: Double = 1.0

    private var currentGeneration: UInt64 = 0
    private var configuredURL: URL?
    private var configuredTargetWidth: Int = 240
    private var openedURL: URL?
    private typealias ThumbnailRequest = (time: TimeInterval, generation: UInt64, completion: @Sendable (TimeInterval, NSImage?) -> Void)
    private var pendingRequest: ThumbnailRequest?
    private var queuedRequests: [ThumbnailRequest] = []
    private var isWorkerScheduled = false

    public init() {}

    deinit {
        close()
    }

    /// Configures lazy thumbnail extraction without contending on disk/decoder startup at file open.
    public func open(url: URL, targetWidth: Int = 240) {
        stateLock.lock()
        currentGeneration &+= 1
        let needsResourceClose = (openedURL != nil)
        configuredURL = url.isFileURL ? url : nil
        configuredTargetWidth = targetWidth
        pendingRequest = nil
        queuedRequests.removeAll()
        cache.removeAll()
        cacheOrder.removeAll()
        stateLock.unlock()

        if needsResourceClose {
            workerQueue.async { [weak self] in
                self?.closeResourcesOnWorker()
            }
        }
    }

    public func close() {
        stateLock.lock()
        currentGeneration &+= 1
        configuredURL = nil
        pendingRequest = nil
        queuedRequests.removeAll()
        let needsWorkerSync = (openedURL != nil || isWorkerScheduled)
        stateLock.unlock()

        if needsWorkerSync {
            workerQueue.sync {
                closeResourcesOnWorker()
            }
        }

        stateLock.lock()
        cache.removeAll()
        cacheOrder.removeAll()
        stateLock.unlock()
    }

    public func requestThumbnail(
        at seconds: TimeInterval,
        coalesce: Bool = true,
        completion: @escaping @Sendable (TimeInterval, NSImage?) -> Void
    ) {
        let bucket = Int(max(0, seconds) / bucketSeconds)

        stateLock.lock()
        if let cached = cache[bucket] {
            stateLock.unlock()
            DispatchQueue.main.async {
                completion(seconds, cached)
            }
            return
        }

        let gen = currentGeneration
        if coalesce {
            pendingRequest = (seconds, gen, completion)
        } else {
            // Keep non-coalesced batch requests (e.g. search drawer visible rows) in FIFO order.
            if queuedRequests.count >= 24 {
                queuedRequests.removeFirst()
            }
            queuedRequests.append((seconds, gen, completion))
        }
        let shouldSchedule = !isWorkerScheduled
        if shouldSchedule {
            isWorkerScheduled = true
        }
        stateLock.unlock()

        if shouldSchedule {
            workerQueue.async { [weak self] in
                self?.processPendingRequests()
            }
        }
    }

    /// Synchronous helper primarily for deterministic automated testing.
    public func generateSync(url: URL, at seconds: TimeInterval, targetWidth: Int = 240) -> NSImage? {
        var result: NSImage?
        workerQueue.sync {
            openOnWorker(url: url, targetWidth: targetWidth)
            result = decodeFrameImageOnWorker(at: seconds)
            closeResourcesOnWorker()
        }
        return result
    }

    private func openOnWorker(url: URL, targetWidth: Int) {
        closeResourcesOnWorker()
        guard url.isFileURL else { return }

        var options: OpaquePointer?
        av_dict_set(&options, "probesize", "1572864", 0)
        av_dict_set(&options, "analyzeduration", "1000000", 0)
        defer {
            if options != nil {
                av_dict_free(&options)
            }
        }

        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let openRet = url.path.withCString { cPath in
            avformat_open_input(&fmtCtx, cPath, nil, &options)
        }
        guard openRet >= 0, let opened = fmtCtx else { return }

        opened.pointee.probesize = 1_572_864
        opened.pointee.max_analyze_duration = 1_000_000

        guard avformat_find_stream_info(opened, nil) >= 0 else {
            avformat_close_input(&fmtCtx)
            return
        }

        let bestVideo = av_find_best_stream(opened, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        guard bestVideo >= 0,
              let stream = opened.pointee.streams[Int(bestVideo)],
              ff_stream_is_attached_pic(stream) == 0 else {
            avformat_close_input(&fmtCtx)
            return
        }

        var decCtx: UnsafeMutablePointer<AVCodecContext>?
        var isHW: Int32 = 0
        var errBuf = [CChar](repeating: 0, count: 256)
        // Single-threaded software keyframe decode avoids VideoToolbox session churn and multi-thread DPB memory bloat.
        let decRet = ff_open_video_decoder_with_threads(stream, 0, 1, &decCtx, &isHW, &errBuf, errBuf.count)
        guard decRet >= 0, let openedDec = decCtx else {
            avformat_close_input(&fmtCtx)
            return
        }

        let srcW = max(1, Int(openedDec.pointee.width))
        let srcH = max(1, Int(openedDec.pointee.height))
        let scaledW = max(80, targetWidth)
        let scaledH = max(45, (srcH * scaledW / srcW) & ~1)
        let tb = ff_rational_to_double(stream.pointee.time_base)

        formatContext = opened
        codecContext = openedDec
        videoStreamIndex = bestVideo
        streamTimeBase = tb > 0 ? tb : (1.0 / 1000.0)
        thumbWidth = scaledW
        thumbHeight = scaledH
        stateLock.lock()
        openedURL = url
        stateLock.unlock()
    }

    private func closeResourcesOnWorker() {
        if swsContext != nil {
            sws_freeContext(swsContext)
            swsContext = nil
        }
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        if formatContext != nil {
            avformat_close_input(&formatContext)
        }
        videoStreamIndex = -1
        stateLock.lock()
        openedURL = nil
        stateLock.unlock()
    }

    private func ensureOpenedOnWorker(expectedGeneration: UInt64) {
        stateLock.lock()
        guard currentGeneration == expectedGeneration, let url = configuredURL else {
            stateLock.unlock()
            return
        }
        let targetW = configuredTargetWidth
        let alreadyOpenForURL = (openedURL == url && formatContext != nil && codecContext != nil)
        stateLock.unlock()

        if !alreadyOpenForURL {
            openOnWorker(url: url, targetWidth: targetW)
        }
    }

    private func processPendingRequests() {
        while true {
            stateLock.lock()
            let req: ThumbnailRequest
            let isCoalesced: Bool
            if let pending = pendingRequest {
                pendingRequest = nil
                req = pending
                isCoalesced = true
            } else if !queuedRequests.isEmpty {
                req = queuedRequests.removeFirst()
                isCoalesced = false
            } else {
                isWorkerScheduled = false
                stateLock.unlock()
                return
            }
            let currentGen = currentGeneration
            let bucket = Int(max(0, req.time) / bucketSeconds)
            let cachedHit = cache[bucket]
            stateLock.unlock()

            guard req.generation == currentGen else { continue }
            if let cachedHit {
                DispatchQueue.main.async {
                    req.completion(req.time, cachedHit)
                }
                continue
            }

            ensureOpenedOnWorker(expectedGeneration: req.generation)
            let image = decodeFrameImageOnWorker(
                at: req.time,
                expectedGeneration: req.generation,
                abortOnNewPending: isCoalesced
            )

            stateLock.lock()
            let stillValid = (currentGeneration == req.generation)
            if stillValid, let image {
                storeInCache(bucket: bucket, image: image)
            }
            stateLock.unlock()

            if stillValid {
                DispatchQueue.main.async {
                    req.completion(req.time, image)
                }
            }
        }
    }

    private func storeInCache(bucket: Int, image: NSImage) {
        if cache[bucket] == nil {
            cacheOrder.append(bucket)
            if cacheOrder.count > maxCacheEntries {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        cache[bucket] = image
    }

    private func decodeFrameImageOnWorker(
        at seconds: TimeInterval,
        expectedGeneration: UInt64? = nil,
        abortOnNewPending: Bool = true
    ) -> NSImage? {
        guard let fmt = formatContext,
              let dec = codecContext,
              videoStreamIndex >= 0,
              let pkt = av_packet_alloc(),
              let frame = av_frame_alloc() else {
            return nil
        }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_packet_free(&p)
            av_frame_free(&f)
        }

        let targetTS = Int64(max(0, seconds) * Double(ff_time_base()))
        av_seek_frame(fmt, -1, targetTS, ff_seek_flag_backward())
        avcodec_flush_buffers(dec)

        var packetsChecked = 0
        while packetsChecked < 120 {
            if let expectedGeneration {
                stateLock.lock()
                let stale = (currentGeneration != expectedGeneration) || (abortOnNewPending && pendingRequest != nil)
                stateLock.unlock()
                if stale {
                    return nil
                }
            }

            let readRet = av_read_frame(fmt, pkt)
            if readRet < 0 { break }
            defer { av_packet_unref(pkt) }

            guard pkt.pointee.stream_index == videoStreamIndex else { continue }
            packetsChecked += 1

            let sendRet = avcodec_send_packet(dec, pkt)
            if sendRet < 0 && ff_is_eagain(sendRet) == 0 { continue }

            let recvRet = avcodec_receive_frame(dec, frame)
            if recvRet >= 0 {
                defer { av_frame_unref(frame) }
                return convertFrameToNSImage(frame)
            }
        }
        return nil
    }

    private func convertFrameToNSImage(_ frame: UnsafeMutablePointer<AVFrame>) -> NSImage? {
        let srcW = frame.pointee.width
        let srcH = frame.pointee.height
        let srcFmt = AVPixelFormat(rawValue: frame.pointee.format)
        guard srcW > 0, srcH > 0 else { return nil }

        swsContext = sws_getCachedContext(
            swsContext,
            srcW, srcH, srcFmt,
            Int32(thumbWidth), Int32(thumbHeight), AV_PIX_FMT_BGRA,
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil
        )
        guard let sws = swsContext else { return nil }

        let bytesPerRow = thumbWidth * 4
        var bgra = [UInt8](repeating: 0, count: bytesPerRow * thumbHeight)
        let scaled = bgra.withUnsafeMutableBytes { raw -> Int32 in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return ff_sws_scale_frame_to_bgra(sws, frame, base, Int32(bytesPerRow))
        }
        guard scaled > 0 else { return nil }

        let data = Data(bgra)
        guard let provider = CGDataProvider(data: data as CFData),
              let cgImage = CGImage(
                width: thumbWidth,
                height: thumbHeight,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            return nil
        }

        return NSImage(cgImage: cgImage, size: NSSize(width: thumbWidth, height: thumbHeight))
    }
}
