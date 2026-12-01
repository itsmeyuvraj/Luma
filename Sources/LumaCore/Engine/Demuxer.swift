import CFFmpeg
import Foundation

public enum DemuxerError: Error, LocalizedError {
    case openFailed(String)
    case streamInfoFailed(String)
    case noPlayableStreams

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Failed to open media: \(msg)"
        case .streamInfoFailed(let msg): return "Failed to probe streams: \(msg)"
        case .noPlayableStreams: return "No playable video or audio streams found."
        }
    }
}

public final class Demuxer: @unchecked Sendable {
    private let stateLock = NSCondition()
    private var formatContext: UnsafeMutablePointer<AVFormatContext>?
    private var demuxThread: Thread?

    private var videoStreamIndex: Int32 = -1
    private var audioStreamIndex: Int32 = -1
    private var subtitleStreamIndex: Int32 = -1

    private var videoEpoch: UInt64 = 1
    private var audioEpoch: UInt64 = 1
    private var subtitleEpoch: UInt64 = 1
    private var currentSeekEpoch: UInt64 = 1
    private var pendingSeek: (targetSeconds: TimeInterval, epoch: UInt64)?
    private var isPreparingSeek = false
    private var shouldStop = false
    private var isAtEOF = false
    private var loopFinishedSemaphore: DispatchSemaphore?

    public let videoPacketQueue: PacketQueue
    public let audioPacketQueue: PacketQueue
    public let subtitlePacketQueue: PacketQueue

    public var onSeekCompleted: (@Sendable (TimeInterval, UInt64) -> Void)?
    public var onTrackChanged: (@Sendable (MediaTrackKind, Int32, UInt64) -> Void)?

    public init(
        videoPacketQueue: PacketQueue = PacketQueue(maxBytes: 64 * 1024 * 1024),
        audioPacketQueue: PacketQueue = PacketQueue(maxBytes: 8 * 1024 * 1024),
        subtitlePacketQueue: PacketQueue = PacketQueue(maxBytes: 2 * 1024 * 1024)
    ) {
        self.videoPacketQueue = videoPacketQueue
        self.audioPacketQueue = audioPacketQueue
        self.subtitlePacketQueue = subtitlePacketQueue
    }

    deinit {
        close()
    }

    public func open(url: URL) throws -> MediaMetadata {
        close()

        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        var options: OpaquePointer?
        if !url.isFileURL {
            av_dict_set(&options, "reconnect", "1", 0)
            av_dict_set(&options, "reconnect_streamed", "1", 0)
            av_dict_set(&options, "reconnect_delay_max", "5", 0)
        }
        defer { av_dict_free(&options) }

        let inputPath = url.isFileURL ? url.path : url.absoluteString
        if url.isFileURL {
            av_dict_set(&options, "probesize", "2097152", 0)
            av_dict_set(&options, "analyzeduration", "1500000", 0)
        }
        let openRet = inputPath.withCString { cPath in
            avformat_open_input(&fmtCtx, cPath, nil, &options)
        }
        guard openRet >= 0, let openedCtx = fmtCtx else {
            throw DemuxerError.openFailed(ffmpegErrorString(openRet))
        }

        if url.isFileURL {
            openedCtx.pointee.probesize = 2_097_152
            openedCtx.pointee.max_analyze_duration = 1_500_000
        }
        let infoRet = avformat_find_stream_info(openedCtx, nil)
        guard infoRet >= 0 else {
            avformat_close_input(&fmtCtx)
            throw DemuxerError.streamInfoFailed(ffmpegErrorString(infoRet))
        }

        let metadata = extractMetadata(from: openedCtx, url: url)
        guard !metadata.videoTracks.isEmpty || !metadata.audioTracks.isEmpty else {
            avformat_close_input(&fmtCtx)
            throw DemuxerError.noPlayableStreams
        }

        stateLock.lock()
        self.formatContext = openedCtx
        self.shouldStop = false
        self.isAtEOF = false
        self.pendingSeek = nil
        let epoch = max(max(videoEpoch, audioEpoch), max(subtitleEpoch, currentSeekEpoch)) &+ 1
        self.videoEpoch = epoch
        self.audioEpoch = epoch
        self.subtitleEpoch = epoch
        self.currentSeekEpoch = epoch
        stateLock.unlock()

        videoPacketQueue.resetForReuse(newEpoch: epoch)
        audioPacketQueue.resetForReuse(newEpoch: epoch)
        subtitlePacketQueue.resetForReuse(newEpoch: epoch)

        return metadata
    }

    public func startReading() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard formatContext != nil, demuxThread == nil else { return }
        shouldStop = false
        let sem = DispatchSemaphore(value: 0)
        loopFinishedSemaphore = sem
        let thread = Thread { [weak self] in
            defer { sem.signal() }
            self?.demuxLoop()
        }
        thread.name = "com.luma.demuxer"
        thread.qualityOfService = .userInitiated
        demuxThread = thread
        thread.start()
    }

    /// Begins shutting down demuxing without blocking, allowing sibling pipeline threads to unwind in parallel.
    public func beginClose() {
        stateLock.lock()
        shouldStop = true
        isPreparingSeek = false
        stateLock.broadcast()
        stateLock.unlock()

        videoPacketQueue.abort()
        audioPacketQueue.abort()
        subtitlePacketQueue.abort()
    }

    /// Waits for the demux thread to exit and frees the underlying FFmpeg format context.
    public func finishClose() {
        stateLock.lock()
        let sem = loopFinishedSemaphore
        let thread = demuxThread
        stateLock.unlock()

        if let sem {
            sem.wait()
        } else if let thread, !thread.isFinished {
            while !thread.isFinished {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        stateLock.lock()
        demuxThread = nil
        loopFinishedSemaphore = nil
        if formatContext != nil {
            avformat_close_input(&formatContext)
        }
        videoStreamIndex = -1
        audioStreamIndex = -1
        subtitleStreamIndex = -1
        pendingSeek = nil
        isPreparingSeek = false
        isAtEOF = false
        stateLock.unlock()
    }

    public func close() {
        beginClose()
        finishClose()
    }

    /// Assigns a new seek epoch, flushes packet queues immediately, runs `willCommitSeek` before resuming
    /// demuxing, and wakes the demux thread without ever holding `stateLock` across FFmpeg seek I/O.
    @discardableResult
    public func requestSeek(
        to seconds: TimeInterval,
        willCommitSeek: ((_ targetSeconds: TimeInterval, _ newEpoch: UInt64) -> Void)? = nil
    ) -> UInt64 {
        let clamped = max(0.0, seconds)

        stateLock.lock()
        let newEpoch = max(max(videoEpoch, audioEpoch), max(subtitleEpoch, currentSeekEpoch)) &+ 1
        videoEpoch = newEpoch
        audioEpoch = newEpoch
        subtitleEpoch = newEpoch
        currentSeekEpoch = newEpoch
        isPreparingSeek = true
        isAtEOF = false
        stateLock.broadcast()
        stateLock.unlock()

        videoPacketQueue.flush(newEpoch: newEpoch)
        audioPacketQueue.flush(newEpoch: newEpoch)
        subtitlePacketQueue.flush(newEpoch: newEpoch)

        willCommitSeek?(clamped, newEpoch)

        stateLock.lock()
        if currentSeekEpoch == newEpoch {
            pendingSeek = (clamped, newEpoch)
            isAtEOF = false
        }
        isPreparingSeek = false
        stateLock.broadcast()
        stateLock.unlock()
        return newEpoch
    }

    public func selectStream(kind: MediaTrackKind, streamIndex: Int32) -> UInt64 {
        stateLock.lock()
        let newEpoch: UInt64
        switch kind {
        case .video:
            videoStreamIndex = streamIndex
            videoEpoch &+= 1
            newEpoch = videoEpoch
        case .audio:
            audioStreamIndex = streamIndex
            audioEpoch &+= 1
            newEpoch = audioEpoch
        case .subtitle:
            subtitleStreamIndex = streamIndex
            subtitleEpoch &+= 1
            newEpoch = subtitleEpoch
        }
        stateLock.broadcast()
        stateLock.unlock()

        switch kind {
        case .video: videoPacketQueue.resetForReuse(newEpoch: newEpoch)
        case .audio: audioPacketQueue.resetForReuse(newEpoch: newEpoch)
        case .subtitle: subtitlePacketQueue.resetForReuse(newEpoch: newEpoch)
        }
        onTrackChanged?(kind, streamIndex, newEpoch)
        return newEpoch
    }

    public func streamPointer(at index: Int32) -> UnsafeMutablePointer<AVStream>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard let ctx = formatContext, index >= 0, UInt32(index) < ctx.pointee.nb_streams else {
            return nil
        }
        return ctx.pointee.streams[Int(index)]
    }

    public var activeVideoStreamIndex: Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return videoStreamIndex
    }

    public var activeAudioStreamIndex: Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return audioStreamIndex
    }

    public var activeSubtitleStreamIndex: Int32 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return subtitleStreamIndex
    }

    private func demuxLoop() {
        guard let pkt = av_packet_alloc() else { return }
        defer {
            var pktPtr: UnsafeMutablePointer<AVPacket>? = pkt
            av_packet_free(&pktPtr)
        }

        while true {
            stateLock.lock()
            while isPreparingSeek && !shouldStop {
                stateLock.wait()
            }
            if shouldStop || formatContext == nil {
                stateLock.unlock()
                break
            }

            if let seek = pendingSeek, let ctx = formatContext {
                pendingSeek = nil
                isAtEOF = false
                let seekEpoch = seek.epoch
                let seekSeconds = seek.targetSeconds
                stateLock.unlock()

                let targetTS = Int64(seekSeconds * Double(ff_time_base()))
                av_seek_frame(ctx, -1, targetTS, ff_seek_flag_backward())

                stateLock.lock()
                let stale = shouldStop || isPreparingSeek || currentSeekEpoch != seekEpoch || pendingSeek != nil
                let callback = stale ? nil : onSeekCompleted
                stateLock.unlock()

                callback?(seekSeconds, seekEpoch)
                continue
            }

            if isAtEOF {
                stateLock.wait()
                stateLock.unlock()
                continue
            }

            guard let ctx = formatContext else {
                stateLock.unlock()
                break
            }
            let vEpoch = videoEpoch
            let aEpoch = audioEpoch
            let sEpoch = subtitleEpoch
            let vIdx = videoStreamIndex
            let aIdx = audioStreamIndex
            let sIdx = subtitleStreamIndex
            stateLock.unlock()

            let readRet = av_read_frame(ctx, pkt)
            if readRet < 0 {
                if ff_is_eof(readRet) != 0 {
                    videoPacketQueue.markEOF()
                    audioPacketQueue.markEOF()
                    subtitlePacketQueue.markEOF()
                    stateLock.lock()
                    isAtEOF = true
                    stateLock.unlock()
                } else {
                    stateLock.lock()
                    if !shouldStop && pendingSeek == nil && !isPreparingSeek {
                        _ = stateLock.wait(until: Date(timeIntervalSinceNow: 0.005))
                    }
                    stateLock.unlock()
                }
                continue
            }

            let streamIdx = pkt.pointee.stream_index
            if streamIdx == vIdx {
                let box = AVPacketBox(movingFrom: pkt, epoch: vEpoch)
                _ = videoPacketQueue.push(box)
            } else if streamIdx == aIdx {
                let box = AVPacketBox(movingFrom: pkt, epoch: aEpoch)
                _ = audioPacketQueue.push(box)
            } else if streamIdx == sIdx {
                let box = AVPacketBox(movingFrom: pkt, epoch: sEpoch)
                _ = subtitlePacketQueue.push(box)
            } else {
                av_packet_unref(pkt)
            }
        }
    }

    private func extractMetadata(from ctx: UnsafeMutablePointer<AVFormatContext>, url: URL) -> MediaMetadata {
        var videoTracks: [MediaTrackInfo] = []
        var audioTracks: [MediaTrackInfo] = []
        var subtitleTracks: [MediaTrackInfo] = []

        let bestVideo = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        let bestAudio = av_find_best_stream(ctx, AVMEDIA_TYPE_AUDIO, -1, bestVideo, nil, 0)
        let bestSub = av_find_best_stream(ctx, AVMEDIA_TYPE_SUBTITLE, -1, bestAudio >= 0 ? bestAudio : bestVideo, nil, 0)

        var selectedVideo: Int32 = -1
        var selectedAudio: Int32 = -1
        var selectedSub: Int32 = -1

        let streamCount = Int(ctx.pointee.nb_streams)
        for i in 0..<streamCount {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar else { continue }

            let streamIdx = Int32(i)
            let codecName = String(cString: avcodec_get_name(codecpar.pointee.codec_id))
            let language = ff_stream_metadata_value(stream, "language").map { String(cString: $0) }
            let title = ff_stream_metadata_value(stream, "title").map { String(cString: $0) }
            let isDefaultDisposition = (stream.pointee.disposition & AV_DISPOSITION_DEFAULT) != 0

            switch codecpar.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                if ff_stream_is_attached_pic(stream) != 0 { continue }
                let avgFPS = ff_rational_to_double(stream.pointee.avg_frame_rate)
                let rFPS = ff_rational_to_double(stream.pointee.r_frame_rate)
                let fps = avgFPS > 0 ? avgFPS : rFPS
                let isBest = (streamIdx == bestVideo) || (selectedVideo < 0 && isDefaultDisposition)
                let info = MediaTrackInfo(
                    id: streamIdx,
                    kind: .video,
                    codecName: codecName,
                    language: language,
                    title: title,
                    isDefault: isBest,
                    width: Int(codecpar.pointee.width),
                    height: Int(codecpar.pointee.height),
                    fps: fps,
                    sampleRate: 0,
                    channels: 0
                )
                videoTracks.append(info)
                if selectedVideo < 0 || streamIdx == bestVideo {
                    selectedVideo = streamIdx
                }

            case AVMEDIA_TYPE_AUDIO:
                let channels = Int(codecpar.pointee.ch_layout.nb_channels)
                let sampleRate = Int(codecpar.pointee.sample_rate)
                let isBest = (streamIdx == bestAudio) || (selectedAudio < 0 && isDefaultDisposition)
                let info = MediaTrackInfo(
                    id: streamIdx,
                    kind: .audio,
                    codecName: codecName,
                    language: language,
                    title: title,
                    isDefault: isBest,
                    width: 0,
                    height: 0,
                    fps: 0,
                    sampleRate: sampleRate,
                    channels: channels
                )
                audioTracks.append(info)
                if selectedAudio < 0 || streamIdx == bestAudio {
                    selectedAudio = streamIdx
                }

            case AVMEDIA_TYPE_SUBTITLE:
                let isBest = (streamIdx == bestSub) || isDefaultDisposition
                let info = MediaTrackInfo(
                    id: streamIdx,
                    kind: .subtitle,
                    codecName: codecName,
                    language: language,
                    title: title,
                    isDefault: isBest,
                    width: 0,
                    height: 0,
                    fps: 0,
                    sampleRate: 0,
                    channels: 0
                )
                subtitleTracks.append(info)
                if selectedSub < 0 && (streamIdx == bestSub || isDefaultDisposition) {
                    selectedSub = streamIdx
                }

            default:
                break
            }
        }

        stateLock.lock()
        self.videoStreamIndex = selectedVideo
        self.audioStreamIndex = selectedAudio
        self.subtitleStreamIndex = selectedSub
        stateLock.unlock()

        var chapters: [ChapterInfo] = []
        let nbChapters = Int(ctx.pointee.nb_chapters)
        for c in 0..<nbChapters {
            guard let ch = ctx.pointee.chapters[c] else { continue }
            let tb = ff_rational_to_double(ch.pointee.time_base)
            let start = Double(ch.pointee.start) * tb
            let end = Double(ch.pointee.end) * tb
            let chTitle: String
            if let md = ch.pointee.metadata,
               let entry = av_dict_get(md, "title", nil, 0),
               let val = entry.pointee.value {
                chTitle = String(cString: val)
            } else {
                chTitle = "Chapter \(c + 1)"
            }
            chapters.append(ChapterInfo(id: ch.pointee.id, title: chTitle, startTime: start, endTime: end))
        }

        let rawDuration = ctx.pointee.duration
        let duration: TimeInterval = rawDuration > 0 && rawDuration != ff_nopts_value()
            ? Double(rawDuration) / Double(ff_time_base())
            : 0.0

        let title = ff_format_metadata_value(ctx, "title").map { String(cString: $0) }
            ?? url.deletingPathExtension().lastPathComponent

        return MediaMetadata(
            url: url,
            title: title,
            duration: duration,
            videoTracks: videoTracks,
            audioTracks: audioTracks,
            subtitleTracks: subtitleTracks,
            chapters: chapters
        )
    }
}

func stringFromCBuffer(_ buffer: [CChar]) -> String {
    let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

func ffmpegErrorString(_ code: Int32) -> String {
    var buffer = [CChar](repeating: 0, count: 256)
    ff_error_string(code, &buffer, buffer.count)
    return stringFromCBuffer(buffer)
}
