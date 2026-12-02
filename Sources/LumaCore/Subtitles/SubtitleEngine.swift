import AppKit
import CFFmpeg
import CoreGraphics
import CoreText
import Darwin
import Foundation

/// Parses external SRT/WebVTT/ASS files and embedded FFmpeg subtitle packets,
/// manages Primary + Secondary bilingual tracks, and renders active cues to crisp Retina RGBA bitmaps via CoreText.
public final class SubtitleEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var externalCues: [SubtitleCue] = []
    private var volatileCues: [SubtitleCue] = []
    private var embeddedCues: [SubtitleCue] = []
    private var secondaryCues: [SubtitleCue] = []
    private var usingExternal = false

    public static let isLibassAvailableOnSystem: Bool = {
        let candidates = [
            "/opt/homebrew/opt/libass/lib/libass.dylib",
            "/usr/local/opt/libass/lib/libass.dylib"
        ]
        for path in candidates {
            if let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) {
                dlclose(handle)
                return true
            }
        }
        return false
    }()

    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var streamTimeBase: Double = 1.0 / 1000.0
    private var activeEpoch: UInt64 = 0
    private var flushedCodecEpoch: UInt64 = 0
    private final class LoopExitState: @unchecked Sendable {
        let condition = NSCondition()
        var finished = false
    }

    private var decodeThread: Thread?
    private var loopExitState: LoopExitState?
    private var shouldStop = false

    private let packetQueue: PacketQueue

    public init(packetQueue: PacketQueue) {
        self.packetQueue = packetQueue
    }

    deinit {
        stopEmbeddedDecoder()
    }

    public static func decodeTextFile(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if data.starts(with: [0xFF, 0xFE]), let decoded = String(data: data, encoding: .utf16LittleEndian) {
            return decoded
        }
        if data.starts(with: [0xFE, 0xFF]), let decoded = String(data: data, encoding: .utf16BigEndian) {
            return decoded
        }
        for encoding in [String.Encoding.utf8, .windowsCP1252, .isoLatin1] {
            if let decoded = String(data: data, encoding: encoding) {
                return decoded
            }
        }
        var detectedEncoding: UInt = 0
        return try NSString(contentsOf: url, usedEncoding: &detectedEncoding) as String
    }

    public func loadExternalFile(at url: URL) throws {
        let content = try Self.decodeTextFile(at: url)
        let cues = SubtitleParser.parse(content: content)
        lock.lock()
        externalCues = cues
        volatileCues = []
        usingExternal = true
        lock.unlock()
    }

    public func loadSecondaryExternalFile(at url: URL) throws {
        let content = try Self.decodeTextFile(at: url)
        let cues = SubtitleParser.parse(content: content)
        lock.lock()
        secondaryCues = cues
        lock.unlock()
    }

    public func setSecondaryCues(_ cues: [SubtitleCue]) {
        lock.lock()
        secondaryCues = cues
        lock.unlock()
    }

    public func clearSecondary() {
        lock.lock()
        secondaryCues = []
        lock.unlock()
    }

    public func currentSecondaryTextCues() -> [SubtitleCue] {
        lock.lock()
        let cues = secondaryCues
        lock.unlock()
        return cues.filter { !$0.text.isEmpty }
    }

    public func setGeneratedCues(_ cues: [SubtitleCue], volatile: [SubtitleCue] = []) {
        lock.lock()
        externalCues = cues
        volatileCues = volatile
        usingExternal = true
        lock.unlock()
    }

    public func currentTextCues() -> [SubtitleCue] {
        lock.lock()
        let cues = usingExternal ? externalCues : embeddedCues
        lock.unlock()
        return cues.filter { !$0.text.isEmpty }
    }

    /// Fast subtitle-only container indexer discarding audio/video packets (`AVDISCARD_ALL`)
    /// so all cues across a multi-GB movie extract in `< 300 ms`.
    public static func extractAllTextCues(from mediaURL: URL, streamIndex: Int32) -> [SubtitleCue] {
        guard streamIndex >= 0 else { return [] }
        var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
        let inputPath = mediaURL.isFileURL ? mediaURL.path : mediaURL.absoluteString
        guard inputPath.withCString({ avformat_open_input(&fmtCtx, $0, nil, nil) }) >= 0,
              let ctx = fmtCtx else {
            return []
        }
        defer { avformat_close_input(&fmtCtx) }

        guard avformat_find_stream_info(ctx, nil) >= 0,
              UInt32(streamIndex) < ctx.pointee.nb_streams,
              let stream = ctx.pointee.streams[Int(streamIndex)] else {
            return []
        }

        // Discard video & audio packets in demuxer so indexing a full 2-hour MKV takes ~50-250ms.
        ff_set_non_subtitle_streams_discard(ctx, streamIndex)

        var decCtx: UnsafeMutablePointer<AVCodecContext>?
        var errBuf = [CChar](repeating: 0, count: 256)
        guard ff_open_subtitle_decoder(stream, &decCtx, &errBuf, errBuf.count) >= 0,
              let openedDec = decCtx else {
            return []
        }
        defer { avcodec_free_context(&decCtx) }

        guard let pkt = av_packet_alloc() else { return [] }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            av_packet_free(&p)
        }

        let tb = ff_rational_to_double(stream.pointee.time_base)
        let timeBase = tb > 0 ? tb : (1.0 / 1000.0)
        var result: [SubtitleCue] = []

        while av_read_frame(ctx, pkt) >= 0 {
            defer { av_packet_unref(pkt) }
            guard pkt.pointee.stream_index == streamIndex else { continue }

            var sub = AVSubtitle()
            var gotSub: Int32 = 0
            let ret = avcodec_decode_subtitle2(openedDec, &sub, &gotSub, pkt)
            guard ret >= 0, gotSub != 0 else { continue }
            defer { avsubtitle_free(&sub) }

            guard pkt.pointee.pts != ff_nopts_value() else { continue }
            let basePTS = Double(pkt.pointee.pts) * timeBase
            let startOffset = Double(sub.start_display_time) / 1000.0
            let hasFiniteEnd = sub.end_display_time > sub.start_display_time && sub.end_display_time < 60_000
            let endOffset = hasFiniteEnd
                ? Double(sub.end_display_time) / 1000.0
                : (pkt.pointee.duration > 0 ? Double(pkt.pointee.duration) * timeBase : 4.0)

            var lines: [String] = []
            var firstParsed: ParsedASSLine?
            for i in 0..<Int(sub.num_rects) {
                guard let rect = sub.rects[i] else { continue }
                if let assPtr = rect.pointee.ass {
                    let parsed = SubtitleParser.parseASSPayload(String(cString: assPtr))
                    if !parsed.text.isEmpty {
                        lines.append(parsed.text)
                        if firstParsed == nil { firstParsed = parsed }
                    }
                } else if let txtPtr = rect.pointee.text {
                    let cleaned = String(cString: txtPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty { lines.append(cleaned) }
                }
            }
            guard !lines.isEmpty else { continue }
            let s = max(0, basePTS + startOffset)
            let e = max(s + 0.2, basePTS + endOffset)
            result.append(SubtitleCue(
                startTime: s,
                endTime: e,
                text: lines.joined(separator: "\n"),
                assAlignment: firstParsed?.alignment,
                assNormalizedPos: firstParsed?.normalizedPos,
                styleSpans: firstParsed?.styleSpans ?? []
            ))
        }
        return result
    }

    public func clearExternal() {
        lock.lock()
        externalCues = []
        volatileCues = []
        usingExternal = false
        lock.unlock()
    }

    public var isEmbeddedDecoderRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return decodeThread != nil
    }

    public func configureEmbedded(stream: UnsafeMutablePointer<AVStream>, epoch: UInt64) throws {
        stopEmbeddedDecoder()

        var outCtx: UnsafeMutablePointer<AVCodecContext>?
        var errBuf = [CChar](repeating: 0, count: 256)
        let ret = ff_open_subtitle_decoder(stream, &outCtx, &errBuf, errBuf.count)
        guard ret >= 0, let openedCtx = outCtx else {
            throw DemuxerError.openFailed(stringFromCBuffer(errBuf))
        }

        let tb = ff_rational_to_double(stream.pointee.time_base)

        lock.lock()
        codecContext = openedCtx
        streamTimeBase = tb > 0 ? tb : (1.0 / 1000.0)
        activeEpoch = epoch
        flushedCodecEpoch = epoch
        embeddedCues.removeAll()
        usingExternal = false
        shouldStop = false
        lock.unlock()
    }

    public func startEmbeddedDecoder() {
        lock.lock()
        defer { lock.unlock() }
        guard codecContext != nil, decodeThread == nil else { return }
        shouldStop = false
        let exitState = LoopExitState()
        loopExitState = exitState
        let thread = Thread { [weak self] in
            defer {
                exitState.condition.lock()
                exitState.finished = true
                exitState.condition.broadcast()
                exitState.condition.unlock()
            }
            self?.decodeLoop()
        }
        thread.name = "com.luma.subtitledecoder"
        thread.qualityOfService = .userInitiated
        decodeThread = thread
        thread.start()
    }

    public func flushForSeek(newEpoch: UInt64) {
        lock.lock()
        activeEpoch = newEpoch
        embeddedCues.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    public func beginStopEmbeddedDecoder() {
        lock.lock()
        shouldStop = true
        let hasThread = (decodeThread != nil)
        lock.unlock()

        if hasThread {
            packetQueue.abort()
        }
    }

    public func finishStopEmbeddedDecoder() {
        lock.lock()
        let exitState = loopExitState
        let thread = decodeThread
        lock.unlock()

        if let exitState {
            exitState.condition.lock()
            while !exitState.finished {
                exitState.condition.wait()
            }
            exitState.condition.unlock()
        } else if let thread, !thread.isFinished {
            while !thread.isFinished {
                Thread.sleep(forTimeInterval: 0.002)
            }
        }

        lock.lock()
        decodeThread = nil
        loopExitState = nil
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        embeddedCues.removeAll()
        lock.unlock()
    }

    public func stopEmbeddedDecoder() {
        beginStopEmbeddedDecoder()
        finishStopEmbeddedDecoder()
    }

    public func activeCue(at time: TimeInterval, delay: TimeInterval = 0) -> SubtitleCue? {
        let queryTime = time - delay
        lock.lock()
        let cues = usingExternal ? externalCues : embeddedCues
        let liveVolatile = usingExternal ? volatileCues : []
        lock.unlock()

        for cue in cues.reversed() where queryTime >= cue.startTime && queryTime <= cue.endTime {
            return cue
        }
        for cue in liveVolatile.reversed() where queryTime >= cue.startTime && queryTime <= cue.endTime {
            return cue
        }
        return nil
    }

    public func activeSecondaryCue(at time: TimeInterval, delay: TimeInterval = 0) -> SubtitleCue? {
        let queryTime = time - delay
        lock.lock()
        let cues = secondaryCues
        lock.unlock()

        for cue in cues.reversed() where queryTime >= cue.startTime && queryTime <= cue.endTime {
            return cue
        }
        return nil
    }

    private func decodeLoop() {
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
                packetQueue.waitAfterEOF(expectedEpoch: eofEpoch)
            case .packet(let packetBox):
                lock.lock()
                let expectedEpoch = activeEpoch
                let needsFlush = (flushedCodecEpoch != expectedEpoch)
                if needsFlush {
                    flushedCodecEpoch = expectedEpoch
                }
                guard packetBox.epoch == expectedEpoch, let ctx = codecContext else {
                    lock.unlock()
                    continue
                }
                lock.unlock()

                if needsFlush {
                    avcodec_flush_buffers(ctx)
                }

                var sub = AVSubtitle()
                var gotSub: Int32 = 0
                let ret = avcodec_decode_subtitle2(ctx, &sub, &gotSub, packetBox.pointer)
                guard ret >= 0, gotSub != 0 else { continue }
                defer { avsubtitle_free(&sub) }

                let pkt = packetBox.pointer.pointee
                let basePTS: TimeInterval
                if pkt.pts != ff_nopts_value() {
                    basePTS = Double(pkt.pts) * streamTimeBase
                } else {
                    continue
                }

                let startOffset = Double(sub.start_display_time) / 1000.0
                let hasFiniteEnd = sub.end_display_time > sub.start_display_time && sub.end_display_time < 60_000
                let endOffset = hasFiniteEnd
                    ? Double(sub.end_display_time) / 1000.0
                    : (pkt.duration > 0 ? Double(pkt.duration) * streamTimeBase : 6.0)
                let cueStart = max(0, basePTS + startOffset)
                let cueEnd = max(cueStart + 0.1, basePTS + endOffset)

                // PGS clear-screen packet (0 rects) terminates any open-ended previous bitmap cue.
                if sub.num_rects == 0 {
                    lock.lock()
                    if activeEpoch == expectedEpoch, let lastIdx = embeddedCues.indices.last {
                        let prev = embeddedCues[lastIdx]
                        if prev.endTime > cueStart {
                            embeddedCues[lastIdx] = SubtitleCue(
                                id: prev.id,
                                startTime: prev.startTime,
                                endTime: cueStart,
                                text: prev.text,
                                bitmap: prev.bitmap
                            )
                        }
                    }
                    lock.unlock()
                    continue
                }

                var lines: [String] = []
                var firstParsed: ParsedASSLine?
                var bitmapRects: [UnsafeMutablePointer<AVSubtitleRect>] = []
                for i in 0..<Int(sub.num_rects) {
                    guard let rect = sub.rects[i] else { continue }
                    if rect.pointee.type == SUBTITLE_BITMAP {
                        bitmapRects.append(rect)
                    } else if let assPtr = rect.pointee.ass {
                        let parsed = SubtitleParser.parseASSPayload(String(cString: assPtr))
                        if !parsed.text.isEmpty {
                            lines.append(parsed.text)
                            if firstParsed == nil { firstParsed = parsed }
                        }
                    } else if let txtPtr = rect.pointee.text {
                        let cleaned = String(cString: txtPtr).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !cleaned.isEmpty { lines.append(cleaned) }
                    }
                }

                let bitmapPayload: SubtitleBitmapPayload? = buildBitmapPayload(
                    rects: bitmapRects,
                    canvasWidth: Int(ctx.pointee.width),
                    canvasHeight: Int(ctx.pointee.height)
                )

                guard !lines.isEmpty || bitmapPayload != nil else { continue }
                let cue = SubtitleCue(
                    startTime: cueStart,
                    endTime: cueEnd,
                    text: lines.joined(separator: "\n"),
                    bitmap: bitmapPayload,
                    assAlignment: firstParsed?.alignment,
                    assNormalizedPos: firstParsed?.normalizedPos,
                    styleSpans: firstParsed?.styleSpans ?? []
                )

                lock.lock()
                if activeEpoch == expectedEpoch {
                    if let lastIdx = embeddedCues.indices.last,
                       embeddedCues[lastIdx].bitmap != nil,
                       embeddedCues[lastIdx].endTime > cueStart {
                        let prev = embeddedCues[lastIdx]
                        embeddedCues[lastIdx] = SubtitleCue(
                            id: prev.id,
                            startTime: prev.startTime,
                            endTime: cueStart,
                            text: prev.text,
                            bitmap: prev.bitmap
                        )
                    }
                    embeddedCues.append(cue)
                    if embeddedCues.count > 400 {
                        embeddedCues.removeFirst(embeddedCues.count - 300)
                    }
                }
                lock.unlock()
            }
        }
    }

    private func buildBitmapPayload(
        rects: [UnsafeMutablePointer<AVSubtitleRect>],
        canvasWidth: Int,
        canvasHeight: Int
    ) -> SubtitleBitmapPayload? {
        let valid = rects.filter { $0.pointee.w > 0 && $0.pointee.h > 0 }
        guard !valid.isEmpty else { return nil }

        let minX = valid.map { Int($0.pointee.x) }.min() ?? 0
        let minY = valid.map { Int($0.pointee.y) }.min() ?? 0
        let maxX = valid.map { Int($0.pointee.x + $0.pointee.w) }.max() ?? 1
        let maxY = valid.map { Int($0.pointee.y + $0.pointee.h) }.max() ?? 1

        let boxW = max(1, maxX - minX)
        let boxH = max(1, maxY - minY)
        let frameW = max(canvasWidth > 0 ? canvasWidth : 1920, maxX)
        let frameH = max(canvasHeight > 0 ? canvasHeight : 1080, maxY)

        var canvas = [UInt8](repeating: 0, count: boxW * boxH * 4)
        for rect in valid {
            let rw = Int(rect.pointee.w)
            let rh = Int(rect.pointee.h)
            var rectRGBA = [UInt8](repeating: 0, count: rw * rh * 4)
            let convRes = rectRGBA.withUnsafeMutableBytes { raw -> Int32 in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
                return ff_subtitle_bitmap_to_rgba(rect, base, Int32(rw * 4))
            }
            guard convRes >= 0 else { continue }

            let dstOffX = Int(rect.pointee.x) - minX
            let dstOffY = Int(rect.pointee.y) - minY
            for row in 0..<rh {
                let srcStart = row * rw * 4
                let dstStart = ((dstOffY + row) * boxW + dstOffX) * 4
                canvas.replaceSubrange(dstStart..<(dstStart + rw * 4), with: rectRGBA[srcStart..<(srcStart + rw * 4)])
            }
        }

        return SubtitleBitmapPayload(
            width: boxW,
            height: boxH,
            normalizedX: Float(minX) / Float(frameW),
            normalizedY: Float(minY) / Float(frameH),
            normalizedWidth: Float(boxW) / Float(frameW),
            normalizedHeight: Float(boxH) / Float(frameH),
            rgbaBytes: canvas
        )
    }
}

public struct ParsedASSLine: Sendable, Hashable {
    public let text: String
    public let alignment: Int?
    public let normalizedPos: SIMD2<Float>?
    public let styleSpans: [SubtitleStyleSpan]
}

public enum SubtitleParser {
    public static func parse(content: String) -> [SubtitleCue] {
        let normalized = content
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if normalized.contains("[Script Info]") || normalized.contains("Dialogue:") {
            let assCues = parseASSDocument(normalized)
            if !assCues.isEmpty {
                return assCues
            }
        }

        let blocks = normalized.components(separatedBy: "\n\n")
        var cues: [SubtitleCue] = []

        for block in blocks {
            let rawLines = block
                .split(separator: "\n", omittingEmptySubsequences: false)
                .map { String($0) }
            guard !rawLines.isEmpty else { continue }

            var idx = 0
            if rawLines[0].trimmingCharacters(in: .whitespaces) == "WEBVTT" {
                continue
            }
            if rawLines.count >= 2 && Int(rawLines[0].trimmingCharacters(in: .whitespaces)) != nil &&
                rawLines[1].contains("-->") {
                idx = 1
            }

            guard idx < rawLines.count, rawLines[idx].contains("-->") else { continue }
            let timingParts = rawLines[idx].components(separatedBy: "-->")
            guard timingParts.count == 2,
                  let start = parseTimestamp(timingParts[0]),
                  let end = parseTimestamp(timingParts[1].components(separatedBy: .whitespaces).first(where: { !$0.isEmpty }) ?? timingParts[1]) else {
                continue
            }

            let bodyLines = rawLines.dropFirst(idx + 1).joined(separator: "\n")
            let parsed = parseInlineStyledText(bodyLines, playResX: 1280, playResY: 720)
            guard !parsed.text.isEmpty else { continue }
            cues.append(SubtitleCue(
                startTime: start,
                endTime: end,
                text: parsed.text,
                assAlignment: parsed.alignment,
                assNormalizedPos: parsed.normalizedPos,
                styleSpans: parsed.styleSpans
            ))
        }

        return cues
    }

    private static func parseASSDocument(_ text: String) -> [SubtitleCue] {
        var playResX: Float = 1280
        var playResY: Float = 720
        var cues: [SubtitleCue] = []

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            let lower = line.lowercased()
            if lower.hasPrefix("playresx:"), let val = Float(line.dropFirst(9).trimmingCharacters(in: .whitespaces)), val > 0 {
                playResX = val
            } else if lower.hasPrefix("playresy:"), let val = Float(line.dropFirst(9).trimmingCharacters(in: .whitespaces)), val > 0 {
                playResY = val
            } else if line.hasPrefix("Dialogue:") {
                let body = String(line.dropFirst(9)).trimmingCharacters(in: .whitespaces)
                // ASS Events format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
                let parts = body.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
                guard parts.count >= 10,
                      let start = parseTimestamp(String(parts[1])),
                      let end = parseTimestamp(String(parts[2])) else {
                    continue
                }
                let rawPayload = String(parts[9])
                    .replacingOccurrences(of: "\\N", with: "\n")
                    .replacingOccurrences(of: "\\n", with: "\n")
                let parsed = parseInlineStyledText(rawPayload, playResX: playResX, playResY: playResY)
                guard !parsed.text.isEmpty else { continue }
                cues.append(SubtitleCue(
                    startTime: max(0, start),
                    endTime: max(start + 0.1, end),
                    text: parsed.text,
                    assAlignment: parsed.alignment,
                    assNormalizedPos: parsed.normalizedPos,
                    styleSpans: parsed.styleSpans
                ))
            }
        }
        return cues
    }

    public static func cleanASSPayload(_ raw: String) -> String {
        parseASSPayload(raw).text
    }

    public static func parseASSPayload(_ raw: String, playResX: Float = 1280, playResY: Float = 720) -> ParsedASSLine {
        // FFmpeg ASS dialogue rect strings typically look like: "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text"
        let parts = raw.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
        let textPortion = parts.count >= 9 ? String(parts[8]) : raw
        let withNewlines = textPortion
            .replacingOccurrences(of: "\\N", with: "\n")
            .replacingOccurrences(of: "\\n", with: "\n")
        return parseInlineStyledText(withNewlines, playResX: playResX, playResY: playResY)
    }

    private static func parseInlineStyledText(_ input: String, playResX: Float, playResY: Float) -> ParsedASSLine {
        // Strip HTML tags cleanly while tracking simple <b>/<i> if present; ASS overrides carry styling/position tags inside `{...}`.
        var plain = ""
        var spans: [SubtitleStyleSpan] = []
        var curBold = false
        var curItalic = false
        var curColor: UInt32?
        var alignment: Int?
        var normalizedPos: SIMD2<Float>?
        var spanStartUTF16 = 0

        func flushSpanIfNeeded() {
            let currentLen = plain.utf16.count - spanStartUTF16
            if currentLen > 0 && (curBold || curItalic || curColor != nil) {
                spans.append(SubtitleStyleSpan(
                    startOffset: spanStartUTF16,
                    length: currentLen,
                    isBold: curBold,
                    isItalic: curItalic,
                    hexRGB: curColor
                ))
            }
            spanStartUTF16 = plain.utf16.count
        }

        let noHTML = input
            .replacingOccurrences(of: "<b>", with: "{\\b1}", options: .caseInsensitive)
            .replacingOccurrences(of: "</b>", with: "{\\b0}", options: .caseInsensitive)
            .replacingOccurrences(of: "<i>", with: "{\\i1}", options: .caseInsensitive)
            .replacingOccurrences(of: "</i>", with: "{\\i0}", options: .caseInsensitive)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)

        var idx = noHTML.startIndex
        while idx < noHTML.endIndex {
            if noHTML[idx] == "{",
               let closeIdx = noHTML[idx...].firstIndex(of: "}") {
                let tagBlock = String(noHTML[noHTML.index(after: idx)..<closeIdx])
                flushSpanIfNeeded()
                for token in tagBlock.split(separator: "\\") {
                    let t = String(token).trimmingCharacters(in: .whitespaces)
                    if t == "b1" { curBold = true }
                    else if t == "b0" || t == "r" { curBold = false }
                    else if t == "i1" { curItalic = true }
                    else if t == "i0" || t == "r" { curItalic = false }
                    if t == "r" { curColor = nil }
                    else if t.hasPrefix("an"), let n = Int(t.dropFirst(2)), (1...9).contains(n) {
                        alignment = n
                    } else if t.hasPrefix("pos(") && t.hasSuffix(")") {
                        let inner = t.dropFirst(4).dropLast(1)
                        let xy = inner.split(separator: ",")
                        if xy.count == 2, let px = Float(xy[0].trimmingCharacters(in: .whitespaces)),
                           let py = Float(xy[1].trimmingCharacters(in: .whitespaces)) {
                            normalizedPos = SIMD2<Float>(
                                max(0.02, min(0.98, px / max(1, playResX))),
                                max(0.02, min(0.98, py / max(1, playResY)))
                            )
                        }
                    } else if t.hasPrefix("c&H") || t.hasPrefix("1c&H") {
                        let hexRaw = t
                            .replacingOccurrences(of: "1c&H", with: "")
                            .replacingOccurrences(of: "c&H", with: "")
                            .replacingOccurrences(of: "&", with: "")
                        if let bgr = UInt32(hexRaw, radix: 16) {
                            let b = (bgr >> 16) & 0xFF
                            let g = (bgr >> 8) & 0xFF
                            let r = bgr & 0xFF
                            curColor = (r << 16) | (g << 8) | b
                        }
                    }
                }
                idx = noHTML.index(after: closeIdx)
                continue
            }
            plain.append(noHTML[idx])
            idx = noHTML.index(after: idx)
        }
        flushSpanIfNeeded()

        let leadingTrim = plain.prefix(while: { $0.isWhitespace || $0.isNewline }).utf16.count
        let trimmed = plain.trimmingCharacters(in: .whitespacesAndNewlines)
        let maxUTF16 = trimmed.utf16.count
        let adjustedSpans: [SubtitleStyleSpan] = spans.compactMap { span in
            let s = max(0, span.startOffset - leadingTrim)
            let end = min(maxUTF16, (span.startOffset + span.length) - leadingTrim)
            guard end > s else { return nil }
            return SubtitleStyleSpan(startOffset: s, length: end - s, isBold: span.isBold, isItalic: span.isItalic, hexRGB: span.hexRGB)
        }

        return ParsedASSLine(text: trimmed, alignment: alignment, normalizedPos: normalizedPos, styleSpans: adjustedSpans)
    }

    private static func parseTimestamp(_ raw: String) -> TimeInterval? {
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        let components = cleaned.split(separator: ":")
        guard components.count == 2 || components.count == 3 else { return nil }

        if components.count == 3 {
            guard let h = Double(components[0]),
                  let m = Double(components[1]),
                  let s = Double(components[2]) else { return nil }
            return h * 3600.0 + m * 60.0 + s
        } else {
            guard let m = Double(components[0]),
                  let s = Double(components[1]) else { return nil }
            return m * 60.0 + s
        }
    }
}

public struct RenderedSubtitleBitmap: Sendable {
    public let width: Int
    public let height: Int
    public let rgbaBytes: [UInt8]
}

public enum SubtitleRasterizer {
    private static let paddingX: CGFloat = 36
    private static let paddingY: CGFloat = 22

    public static func render(
        text: String,
        maxWidth: Int,
        fontSize: CGFloat,
        fontStyle: SubtitleFontStyle = .avenirNext,
        backgroundStyle: SubtitleBackgroundStyle = .shadow
    ) -> RenderedSubtitleBitmap? {
        let cue = SubtitleCue(startTime: 0, endTime: 1, text: text)
        return render(cue: cue, maxWidth: maxWidth, fontSize: fontSize, fontStyle: fontStyle, backgroundStyle: backgroundStyle)
    }

    public static func render(
        cue: SubtitleCue,
        maxWidth: Int,
        fontSize: CGFloat,
        fontStyle: SubtitleFontStyle = .avenirNext,
        backgroundStyle: SubtitleBackgroundStyle = .shadow
    ) -> RenderedSubtitleBitmap? {
        let text = cue.text
        guard !text.isEmpty, maxWidth > 64 else { return nil }

        let attributed = makeAttributedString(
            cue: cue,
            fontSize: fontSize,
            fontStyle: fontStyle,
            backgroundStyle: backgroundStyle
        )
        let constraint = CGSize(width: CGFloat(maxWidth) - paddingX * 2, height: 600)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        var fitRange = CFRange()
        let textSize = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attributed.length),
            nil,
            constraint,
            &fitRange
        )

        let bmpWidth = min(maxWidth, max(64, Int(ceil(textSize.width + paddingX * 2))))
        let bmpHeight = max(40, Int(ceil(textSize.height + paddingY * 2)))
        var bytes = [UInt8](repeating: 0, count: bmpWidth * bmpHeight * 4)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let rendered = bytes.withUnsafeMutableBytes { raw -> Bool in
            guard let base = raw.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: bmpWidth,
                    height: bmpHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: bmpWidth * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else {
                return false
            }

            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            ctx.setShouldSmoothFonts(true)
            ctx.setAllowsFontSubpixelPositioning(true)
            ctx.setShouldSubpixelPositionFonts(true)

            if backgroundStyle == .softPill {
                let bgRect = CGRect(x: 6, y: 4, width: bmpWidth - 12, height: bmpHeight - 8)
                let pillPath = CGPath(roundedRect: bgRect, cornerWidth: 12, cornerHeight: 12, transform: nil)
                ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 0.45))
                ctx.addPath(pillPath)
                ctx.fillPath()
            }

            let drawRect = CGRect(
                x: paddingX * 0.5,
                y: paddingY * 0.5,
                width: CGFloat(bmpWidth) - paddingX,
                height: CGFloat(bmpHeight) - paddingY
            )
            let framePath = CGPath(rect: drawRect, transform: nil)
            let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), framePath, nil)

            ctx.saveGState()
            let shadowBlur = max(4.0, fontSize * 0.16)
            ctx.setShadow(
                offset: CGSize(width: 0, height: -max(1.5, fontSize * 0.05)),
                blur: shadowBlur,
                color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.92)
            )
            CTFrameDraw(ctFrame, ctx)
            ctx.restoreGState()

            CTFrameDraw(ctFrame, ctx)
            return true
        }

        guard rendered else { return nil }
        return RenderedSubtitleBitmap(width: bmpWidth, height: bmpHeight, rgbaBytes: bytes)
    }

    /// Computes normalized `[0, 1]` bounding boxes inside the rasterized subtitle bitmap for interactive word lookup.
    public static func wordTokens(
        cue: SubtitleCue,
        maxWidth: Int,
        fontSize: CGFloat,
        fontStyle: SubtitleFontStyle = .avenirNext,
        backgroundStyle: SubtitleBackgroundStyle = .shadow
    ) -> [SubtitleWordToken] {
        let text = cue.text
        guard !text.isEmpty, maxWidth > 64 else { return [] }

        let attributed = makeAttributedString(cue: cue, fontSize: fontSize, fontStyle: fontStyle, backgroundStyle: backgroundStyle)
        let constraint = CGSize(width: CGFloat(maxWidth) - paddingX * 2, height: 600)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        var fitRange = CFRange()
        let textSize = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: attributed.length),
            nil,
            constraint,
            &fitRange
        )
        let bmpWidth = CGFloat(min(maxWidth, max(64, Int(ceil(textSize.width + paddingX * 2)))))
        let bmpHeight = CGFloat(max(40, Int(ceil(textSize.height + paddingY * 2))))
        let drawRect = CGRect(x: paddingX * 0.5, y: paddingY * 0.5, width: bmpWidth - paddingX, height: bmpHeight - paddingY)
        let ctFrame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: attributed.length), CGPath(rect: drawRect, transform: nil), nil)

        guard let lines = CTFrameGetLines(ctFrame) as? [CTLine], !lines.isEmpty else { return [] }
        var origins = [CGPoint](repeating: .zero, count: lines.count)
        CTFrameGetLineOrigins(ctFrame, CFRange(location: 0, length: 0), &origins)

        let nsText = text as NSString
        let wordPattern = try? NSRegularExpression(pattern: #"[A-Za-zÀ-ÖØ-öø-ÿ0-9'’-]+"#, options: [])
        let matches = wordPattern?.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length)) ?? []

        var tokens: [SubtitleWordToken] = []
        for match in matches {
            let range = match.range
            let rawWord = nsText.substring(with: range).trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
            guard !rawWord.isEmpty else { continue }

            for (idx, line) in lines.enumerated() {
                let lineRange = CTLineGetStringRange(line)
                guard range.location >= lineRange.location && range.location < lineRange.location + lineRange.length else {
                    continue
                }
                var ascent: CGFloat = 0
                var descent: CGFloat = 0
                CTLineGetTypographicBounds(line, &ascent, &descent, nil)
                let startX = CTLineGetOffsetForStringIndex(line, range.location, nil)
                let endX = CTLineGetOffsetForStringIndex(line, min(lineRange.location + lineRange.length, range.location + range.length), nil)
                let boxX = drawRect.minX + origins[idx].x + min(startX, endX)
                let boxW = max(8, abs(endX - startX))
                let lineBottomY = drawRect.minY + origins[idx].y - descent
                let boxH = max(10, ascent + descent)
                // Flip from CoreGraphics bottom-up Y to top-down UV Y [0, 1]
                let topUVY = Float(1.0 - (lineBottomY + boxH) / bmpHeight)
                tokens.append(SubtitleWordToken(
                    word: rawWord,
                    normalizedX: Float(boxX / bmpWidth),
                    normalizedY: max(0, min(1, topUVY)),
                    normalizedWidth: Float(boxW / bmpWidth),
                    normalizedHeight: Float(boxH / bmpHeight)
                ))
                break
            }
        }
        return tokens
    }

    private static func makeAttributedString(
        cue: SubtitleCue,
        fontSize: CGFloat,
        fontStyle: SubtitleFontStyle,
        backgroundStyle: SubtitleBackgroundStyle
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineSpacing = max(3, fontSize * 0.14)

        let baseFont = resolveFont(style: fontStyle, size: fontSize)
        let strokeWidth: CGFloat = backgroundStyle == .shadow ? -1.4 : -1.0
        let attributes: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: NSColor(calibratedWhite: 0.98, alpha: 1.0),
            .strokeColor: NSColor.black.withAlphaComponent(0.85),
            .strokeWidth: strokeWidth,
            .kern: 0.35,
            .paragraphStyle: paragraph
        ]

        let mutable = NSMutableAttributedString(string: cue.text, attributes: attributes)
        let maxLen = mutable.length
        for span in cue.styleSpans {
            let start = max(0, min(maxLen, span.startOffset))
            let len = max(0, min(maxLen - start, span.length))
            guard len > 0 else { continue }
            let range = NSRange(location: start, length: len)
            if span.isBold || span.isItalic {
                var traits: NSFontTraitMask = []
                if span.isBold { traits.insert(.boldFontMask) }
                if span.isItalic { traits.insert(.italicFontMask) }
                let styledFont = NSFontManager.shared.convert(baseFont, toHaveTrait: traits)
                mutable.addAttribute(.font, value: styledFont, range: range)
            }
            if let rgb = span.hexRGB {
                let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
                let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
                let b = CGFloat(rgb & 0xFF) / 255.0
                mutable.addAttribute(.foregroundColor, value: NSColor(calibratedRed: r, green: g, blue: b, alpha: 1.0), range: range)
            }
        }
        return mutable
    }

    private static func resolveFont(style: SubtitleFontStyle, size: CGFloat) -> NSFont {
        switch style {
        case .avenirNext:
            return NSFont(name: "AvenirNext-DemiBold", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: .semibold)
        case .helveticaNeue:
            return NSFont(name: "HelveticaNeue-Medium", size: size)
                ?? NSFont.systemFont(ofSize: size, weight: .medium)
        case .sfPro:
            let base = NSFont.systemFont(ofSize: size, weight: .semibold)
            if let desc = base.fontDescriptor.withDesign(.rounded),
               let rounded = NSFont(descriptor: desc, size: size) {
                return rounded
            }
            return base
        case .serif:
            let base = NSFont.systemFont(ofSize: size, weight: .semibold)
            if let desc = base.fontDescriptor.withDesign(.serif),
               let serif = NSFont(descriptor: desc, size: size) {
                return serif
            }
            return NSFont(name: "Georgia-Bold", size: size) ?? base
        }
    }
}
