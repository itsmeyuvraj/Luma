import AVFoundation
import CFFmpeg
import CoreVideo
import Darwin
import Foundation
import Metal
import QuartzCore
import XCTest
@testable import LumaCore

final class LumaStressTests: XCTestCase {
    private static let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
    private static var isAddressSanitizerActive: Bool {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__asan_init") != nil
    }

    private var savedVolume: Any?
    private var savedMuted: Any?

    override func setUp() {
        super.setUp()
        let defaults = UserDefaults.standard
        savedVolume = defaults.object(forKey: "luma.volume")
        savedMuted = defaults.object(forKey: "luma.isMuted")
    }

    override func tearDown() {
        let defaults = UserDefaults.standard
        if let savedVolume {
            defaults.set(savedVolume, forKey: "luma.volume")
        } else {
            defaults.removeObject(forKey: "luma.volume")
        }
        if let savedMuted {
            defaults.set(savedMuted, forKey: "luma.isMuted")
        } else {
            defaults.removeObject(forKey: "luma.isMuted")
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_stress_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func requireFFmpeg() throws {
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: Self.ffmpegPath),
            "ffmpeg CLI not found at \(Self.ffmpegPath)"
        )
    }

    private func runFFmpeg(_ args: [String]) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: Self.ffmpegPath)
        proc.arguments = ["-y", "-loglevel", "error"] + args
        let errPipe = Pipe()
        proc.standardError = errPipe
        try proc.run()
        proc.waitUntilExit()
        if proc.terminationStatus != 0 {
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            let errText = String(data: errData, encoding: .utf8) ?? "<binary>"
            XCTFail("ffmpeg failed with status \(proc.terminationStatus): \(errText)")
        }
    }

    private func makeSession(in dir: URL, muted: Bool = true) -> MediaSession {
        let storeURL = dir.appendingPathComponent("history_\(UUID().uuidString).json")
        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        if muted && !session.isMuted {
            session.toggleMute()
        }
        return session
    }

    private func generateHDRMultiMKV(at outURL: URL, in dir: URL) throws {
        let srtURL = dir.appendingPathComponent("sub0.srt")
        let assURL = dir.appendingPathComponent("sub1.ass")
        try """
        1
        00:00:00,000 --> 00:00:03,900
        HDR10 SRT Subtitle Line
        """.write(to: srtURL, atomically: true, encoding: .utf8)

        try """
        [Script Info]
        ScriptType: v4.00+
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:03.90,Default,,0,0,0,,HDR10 ASS Subtitle Line
        """.write(to: assURL, atomically: true, encoding: .utf8)

        // PQ 203-nit reference white corresponds to limited-range 10-bit Y=575, U=512, V=512.
        try runFFmpeg([
            "-f", "lavfi", "-i", "color=c=gray:s=3840x1600:r=24:d=4,format=yuv420p10le,lutyuv=y=575:u=512:v=512",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=4,aformat=channel_layouts=5.1",
            "-f", "lavfi", "-i", "sine=f=880:r=44100:d=4,aformat=channel_layouts=stereo",
            "-i", srtURL.path,
            "-i", assURL.path,
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-map", "3:s", "-map", "4:s",
            "-c:v", "libx265", "-preset", "ultrafast",
            "-x265-params", "log-level=error:hdr-opt=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:max-cll=1000,400:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(10000000,50)",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc", "-color_range", "tv",
            "-c:a:0", "ac3", "-b:a:0", "384k",
            "-c:a:1", "aac", "-b:a:1", "128k",
            "-c:s:0", "srt",
            "-c:s:1", "ass",
            outURL.path
        ])
    }

    private func generateHLGMKV(at outURL: URL) throws {
        // Near-peak limited-range 10-bit HLG neutral signal (Y=940, U=512, V=512) with 4000-nit metadata.
        try runFFmpeg([
            "-f", "lavfi", "-i", "color=c=white:s=640x360:r=24:d=2,format=yuv420p10le,lutyuv=y=940:u=512:v=512",
            "-c:v", "libx265", "-preset", "ultrafast",
            "-x265-params", "log-level=error:colorprim=bt2020:transfer=arib-std-b67:colormatrix=bt2020nc:max-cll=4000,1000:master-display=G(13250,34500)B(7500,3000)R(34000,16000)WP(15635,16450)L(40000000,50)",
            "-color_primaries", "bt2020", "-color_trc", "arib-std-b67", "-colorspace", "bt2020nc", "-color_range", "tv",
            outURL.path
        ])
    }

    private func generateLongGOPMP4(at outURL: URL) throws {
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=1280x720:r=30:d=12",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=12",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "120", "-bf", "4",
            "-c:a", "aac", "-b:a", "128k",
            outURL.path
        ])
    }

    private func generateVFRMKV(at outURL: URL) throws {
        // Non-uniform monotonic PTS simulating VFR capture between ~15fps and ~38fps over 6s.
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=640x360:r=25:d=6,setpts='(N+0.35*sin(N))/25/TB'",
            "-f", "lavfi", "-i", "sine=f=440:r=48000:d=6",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-c:a", "aac", "-b:a", "128k",
            outURL.path
        ])
    }

    private func generateSwOddMKV(at outURL: URL) throws {
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=642x362:r=24:d=2,format=yuv420p",
            "-f", "lavfi", "-i", "testsrc2=s=322x182:r=24:d=2,format=yuv420p",
            "-f", "lavfi", "-i", "testsrc2=s=322x182:r=24:d=2,format=yuv444p,crop=321:181,format=yuv420p",
            "-map", "0:v", "-map", "1:v", "-map", "2:v",
            "-c:v:0", "ffv1", "-c:v:1", "ffv1", "-c:v:2", "ffv1",
            outURL.path
        ])
    }

    private func generateAudioFile(at outURL: URL, sampleRate: Int, codec: String, duration: Double = 1.5) throws {
        try runFFmpeg([
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=\(sampleRate):duration=\(duration)",
            "-ac", "2", "-ar", "\(sampleRate)",
            "-c:a", codec,
            outURL.path
        ])
    }

    private func currentResidentMemoryBytes() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard status == KERN_SUCCESS else { return 0 }
        return info.resident_size
    }

    private func readFloat16Pixels(from texture: MTLTexture) -> [Float16] {
        let count = texture.width * texture.height * 4
        var pixels = [Float16](repeating: 0, count: count)
        pixels.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4 * MemoryLayout<Float16>.stride,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        return pixels
    }

    private func decodeVideoFrames(
        url: URL,
        streamIndex: Int? = nil,
        allowHardware: Bool,
        targetCount: Int
    ) throws -> (frames: [DecodedVideoFrame], usedHardware: Bool) {
        let demuxer = Demuxer()
        let meta = try demuxer.open(url: url)
        guard !meta.videoTracks.isEmpty else {
            throw DemuxerError.noPlayableStreams
        }

        let targetStreamID: Int32
        if let streamIndex {
            targetStreamID = meta.videoTracks[streamIndex].id
            _ = demuxer.selectStream(kind: .video, streamIndex: targetStreamID)
        } else {
            targetStreamID = demuxer.activeVideoStreamIndex
        }

        guard let streamPtr = demuxer.streamPointer(at: targetStreamID) else {
            throw DemuxerError.noPlayableStreams
        }

        let epoch = demuxer.videoPacketQueue.epoch
        let decoder = VideoDecoder(packetQueue: demuxer.videoPacketQueue, frameQueue: VideoFrameQueue(capacity: 8))
        try decoder.configure(stream: streamPtr, epoch: epoch, allowHardware: allowHardware)
        demuxer.startReading()
        decoder.start()
        defer {
            decoder.beginStop()
            demuxer.beginClose()
            decoder.finishStop()
            demuxer.finishClose()
        }

        var frames: [DecodedVideoFrame] = []
        frames.reserveCapacity(targetCount)
        let deadline = Date().addingTimeInterval(15.0)
        while frames.count < targetCount && Date() < deadline {
            if let f = decoder.frameQueue.popBlocking(timeout: 0.25) {
                frames.append(f)
            } else if decoder.frameQueue.reachedEOF {
                break
            }
        }
        return (frames, decoder.usingHardwareDecode)
    }

    private func pumpMainRunLoop(until condition: @escaping @Sendable () -> Bool, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() {
                return true
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        return condition()
    }

    // MARK: - 1. 4K HDR10 Sustained Zero-Copy & Memory Stability + HLG/PQ Check

    func test4KHDRSustainedZeroCopyAndMemoryStability() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let hdrURL = dir.appendingPathComponent("hdr_multi.mkv")
        let hlgURL = dir.appendingPathComponent("hlg.mkv")
        try generateHDRMultiMKV(at: hdrURL, in: dir)
        try generateHLGMKV(at: hlgURL)

        let renderer = try XCTUnwrap(MetalVideoRenderer())
        let demuxer = Demuxer()
        let meta = try demuxer.open(url: hdrURL)
        XCTAssertEqual(meta.videoTracks.count, 1)
        XCTAssertEqual(meta.audioTracks.count, 2)
        XCTAssertEqual(meta.subtitleTracks.count, 2)

        let vStream = try XCTUnwrap(demuxer.streamPointer(at: demuxer.activeVideoStreamIndex))
        let decoder = VideoDecoder(packetQueue: demuxer.videoPacketQueue, frameQueue: VideoFrameQueue(capacity: 8))
        try decoder.configure(stream: vStream, epoch: demuxer.videoPacketQueue.epoch, allowHardware: true)
        XCTAssertTrue(decoder.usingHardwareDecode, "4K 10-bit HEVC must decode via VideoToolbox hardware")

        demuxer.startReading()
        decoder.start()
        defer {
            decoder.beginStop()
            demuxer.beginClose()
            decoder.finishStop()
            demuxer.finishClose()
        }

        let cue = SubtitleCue(startTime: 0, endTime: 4, text: "4K HDR10 Letterbox Subtitle Test")
        let targetSize = CGSize(width: 1920, height: 1080)

        var renderedCount = 0
        var warmupRSS: UInt64 = 0
        var checkedPQWhite = false
        var sawSubtitleAtEDR1 = false
        var sawSubtitleAtEDR4 = false

        let deadline = Date().addingTimeInterval(25.0)
        while renderedCount < 60 && Date() < deadline {
            guard let frame = decoder.frameQueue.popBlocking(timeout: 0.5) else {
                XCTAssertFalse(decoder.frameQueue.reachedEOF, "Unexpected EOF before 60 frames (got \(renderedCount))")
                continue
            }
            XCTAssertTrue(frame.isHardware, "Frame \(renderedCount) fell back to software")
            XCTAssertEqual(frame.width, 3840)
            XCTAssertEqual(frame.height, 1600)
            XCTAssertTrue(frame.colorInfo.transfer == .pq)

            let headroom: Float = renderedCount < 30 ? 4.0 : 1.0
            autoreleasepool {
                let tex = renderer.renderOffscreen(
                    frame: frame,
                    subtitleCue: cue,
                    targetSize: targetSize,
                    edrHeadroom: headroom,
                    scalingMode: .lanczos3
                )
                XCTAssertNotNil(tex, "renderOffscreen returned nil on frame \(renderedCount)")

                if let tex {
                    let shouldInspectPixels = (renderedCount == 5) || (renderedCount == 35)
                    if shouldInspectPixels {
                        let pixels = readFloat16Pixels(from: tex)
                        let w = tex.width
                        let h = tex.height

                        // Check PQ 203-nit reference white near center when headroom == 4.0 (no tone compression).
                        if headroom == 4.0 && !checkedPQWhite {
                            let centerIdx = ((h / 2) * w + (w / 2)) * 4
                            let r = Float(pixels[centerIdx])
                            let g = Float(pixels[centerIdx + 1])
                            let b = Float(pixels[centerIdx + 2])
                            XCTAssertEqual(r, 1.0, accuracy: 0.12, "PQ 203-nit R must map near 1.0 SDR white, got \(r)")
                            XCTAssertEqual(g, 1.0, accuracy: 0.12, "PQ 203-nit G must map near 1.0 SDR white, got \(g)")
                            XCTAssertEqual(b, 1.0, accuracy: 0.12, "PQ 203-nit B must map near 1.0 SDR white, got \(b)")
                            checkedPQWhite = true
                        }

                        // 3840x1600 (2.4:1) in 1920x1080 renders video in y=140..<940.
                        // Verify top bar stays black and bottom letterbox bar (y=945..<1075) contains rendered subtitle pixels.
                        var topBarMax: Float = 0
                        for y in 10..<120 {
                            let idx = (y * w + (w / 2)) * 4
                            topBarMax = max(topBarMax, Float(pixels[idx]), Float(pixels[idx + 1]), Float(pixels[idx + 2]))
                        }
                        XCTAssertLessThan(topBarMax, 0.02, "Top letterbox bar should remain black")

                        var bottomSubMax: Float = 0
                        for y in 945..<1075 {
                            for x in stride(from: 200, to: w - 200, by: 2) {
                                let idx = (y * w + x) * 4
                                bottomSubMax = max(bottomSubMax, Float(pixels[idx]), Float(pixels[idx + 1]), Float(pixels[idx + 2]))
                            }
                        }
                        if headroom == 4.0 {
                            sawSubtitleAtEDR4 = bottomSubMax > 0.25
                        } else {
                            sawSubtitleAtEDR1 = bottomSubMax > 0.25
                        }
                    }
                }
            }

            renderedCount += 1
            if renderedCount == 10 {
                warmupRSS = currentResidentMemoryBytes()
            }
        }

        XCTAssertEqual(renderedCount, 60, "Must render 60 consecutive 4K HDR frames")
        XCTAssertTrue(checkedPQWhite)
        XCTAssertTrue(sawSubtitleAtEDR4, "Subtitle must be visible in bottom 21:9 letterbox bar at edrHeadroom 4.0")
        XCTAssertTrue(sawSubtitleAtEDR1, "Subtitle must be visible in bottom 21:9 letterbox bar at edrHeadroom 1.0")

        let finalRSS = currentResidentMemoryBytes()
        let deltaBytes = finalRSS > warmupRSS ? (finalRSS - warmupRSS) : 0
        let deltaMB = Double(deltaBytes) / (1024.0 * 1024.0)
        print(String(format: "[STRESS_METRIC] 4k_hdr_rss_delta_mb=%.2f", deltaMB))
        XCTAssertLessThan(deltaMB, 64.0, "Resident memory grew by \(String(format: "%.1f", deltaMB)) MB over 50 4K frames")

        // Decode HLG stream and verify it is not double tone-mapped / crushed by BT.2390 at headroom 1.0.
        let (hlgFrames, hlgHW) = try decodeVideoFrames(url: hlgURL, allowHardware: true, targetCount: 4)
        XCTAssertTrue(hlgHW)
        let hlgFrame = try XCTUnwrap(hlgFrames.first)
        XCTAssertTrue(hlgFrame.colorInfo.transfer == .hlg)
        let hlgTex = try XCTUnwrap(renderer.renderOffscreen(frame: hlgFrame, edrHeadroom: 1.0))
        let hlgPixels = readFloat16Pixels(from: hlgTex)
        let hlgCenter = ((hlgTex.height / 2) * hlgTex.width + (hlgTex.width / 2)) * 4
        let hlgGreen = Float(hlgPixels[hlgCenter + 1])
        XCTAssertGreaterThan(hlgGreen, 0.90, "HLG near-peak white at headroom 1.0 should not be crushed (got \(hlgGreen))")
    }

    // MARK: - 2. SPSC Audio Ring Buffer & Clock Torture

    func testSPSCAudioRingBufferAndClockTorture() {
        // Phase A: deterministic mid-flush semantics verification.
        do {
            let ring = SPSCAudioRingBuffer(capacityFrames: 4096, channels: 2, sampleRate: 48_000)
            var pre = [Float](repeating: 0.75, count: 512 * 2)
            let w0 = pre.withUnsafeBufferPointer {
                ring.write(samples: $0.baseAddress!, frameCount: 512, chunkStartPTS: 5.0, epoch: 1)
            }
            XCTAssertEqual(w0, 512)

            // Request epoch 2 flush from seek coordinator before producer applies it.
            ring.requestFlush(epoch: 2)
            XCTAssertNil(ring.currentMediaPTS(expectedEpoch: 1, outputLatencySeconds: 0.0))
            XCTAssertNil(ring.currentMediaPTS(expectedEpoch: 2, outputLatencySeconds: 0.0))
            XCTAssertEqual(ring.availableToReadFrames, 0)

            var left = [Float](repeating: 9.0, count: 256)
            var right = [Float](repeating: 9.0, count: 256)
            let readWhilePending = left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 256)
                }
            }
            XCTAssertEqual(readWhilePending, 0)
            XCTAssertTrue(left.allSatisfy { $0 == 0.0 }, "Consumer must output silence during unapplied flush")
            XCTAssertTrue(right.allSatisfy { $0 == 0.0 }, "Consumer must output silence during unapplied flush")

            // Producer applies flush and pushes post-seek epoch 2 audio at PTS 42.5.
            ring.applyFlush(targetPTS: 42.5, epoch: 2)
            var post = [Float](repeating: 0.25, count: 480 * 2)
            let w1 = post.withUnsafeBufferPointer {
                ring.write(samples: $0.baseAddress!, frameCount: 480, chunkStartPTS: 42.5, epoch: 2)
            }
            XCTAssertEqual(w1, 480)
            XCTAssertNil(ring.currentMediaPTS(expectedEpoch: 1, outputLatencySeconds: 0.0))
            let ptsBeforeRead = ring.currentMediaPTS(expectedEpoch: 2, outputLatencySeconds: 0.0)
            XCTAssertNotNil(ptsBeforeRead)
            XCTAssertEqual(ptsBeforeRead ?? -1, 42.5, accuracy: 0.001)

            let readPost = left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 240)
                }
            }
            XCTAssertEqual(readPost, 240)
            XCTAssertEqual(left[0], 0.25, accuracy: 0.0001)
            let ptsAfterRead = ring.currentMediaPTS(expectedEpoch: 2, outputLatencySeconds: 0.0)
            XCTAssertEqual(ptsAfterRead ?? -1, 42.5 + 240.0 / 48_000.0, accuracy: 0.001)
        }

        // Phase B: 4-thread concurrent torture for 260,000+ frames and 100 rapid epoch flushes.
        let ring = SPSCAudioRingBuffer(capacityFrames: 8192, channels: 2, sampleRate: 48_000)
        ring.reset(initialPTS: 10.0, epoch: 1)
        let targetTotalFrames = 260_000
        let targetFlushes = 100

        final class SharedCoordinator: @unchecked Sendable {
            let lock = NSLock()
            var requestedEpoch: UInt64 = 1
            var doneWriting = false
            var doneFlushing = false
        }
        let shared = SharedCoordinator()

        let producerExp = expectation(description: "Producer 260k finished")
        let consumerExp = expectation(description: "Consumer finished")
        let clockExp = expectation(description: "Clock reader finished")
        let flushExp = expectation(description: "Seek flush coordinator finished")

        // Thread 1: Producer
        DispatchQueue.global(qos: .userInitiated).async {
            var writtenTotal = 0
            var epochWritten = 0
            var appliedEpoch: UInt64 = 1
            var targetPTS: Double = 10.0
            let chunkFrames = 256
            var buf = [Float](repeating: 0, count: chunkFrames * 2)

            while writtenTotal < targetTotalFrames {
                shared.lock.lock()
                let reqEpoch = shared.requestedEpoch
                shared.lock.unlock()

                if reqEpoch > appliedEpoch {
                    appliedEpoch = reqEpoch
                    targetPTS = Double(appliedEpoch) * 10.0
                    epochWritten = 0
                    ring.applyFlush(targetPTS: targetPTS, epoch: appliedEpoch)
                }

                let marker = Float(appliedEpoch)
                for i in 0..<chunkFrames {
                    buf[i * 2] = marker
                    buf[i * 2 + 1] = -marker
                }
                let startPTS = targetPTS + Double(epochWritten) / 48_000.0
                let wrote = buf.withUnsafeBufferPointer {
                    ring.write(samples: $0.baseAddress!, frameCount: chunkFrames, chunkStartPTS: startPTS, epoch: appliedEpoch)
                }
                if wrote > 0 {
                    writtenTotal += wrote
                    epochWritten += wrote
                } else {
                    Thread.sleep(forTimeInterval: 0.0002)
                }
            }

            // Ensure any final pending flush is applied so clock/consumer don't stall waiting.
            shared.lock.lock()
            let finalEpoch = shared.requestedEpoch
            shared.doneWriting = true
            shared.lock.unlock()
            if finalEpoch > appliedEpoch {
                ring.applyFlush(targetPTS: Double(finalEpoch) * 10.0, epoch: finalEpoch)
            }
            producerExp.fulfill()
        }

        // Thread 2: Consumer
        DispatchQueue.global(qos: .userInitiated).async {
            let readChunk = 256
            var left = [Float](repeating: 0, count: readChunk)
            var right = [Float](repeating: 0, count: readChunk)

            while true {
                shared.lock.lock()
                let finished = shared.doneWriting && shared.doneFlushing
                shared.lock.unlock()

                let got = left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: readChunk)
                    }
                }
                for i in 0..<got {
                    XCTAssertEqual(left[i], -right[i], accuracy: 0.0001, "Corrupted stereo pair across concurrent flush")
                    XCTAssertGreaterThanOrEqual(left[i], 1.0)
                }
                for i in got..<readChunk {
                    XCTAssertEqual(left[i], 0.0)
                    XCTAssertEqual(right[i], 0.0)
                }

                if finished && ring.availableToReadFrames == 0 {
                    break
                }
                if got == 0 {
                    Thread.sleep(forTimeInterval: 0.0002)
                }
            }
            consumerExp.fulfill()
        }

        // Thread 3: Clock reader
        DispatchQueue.global(qos: .userInitiated).async {
            var lastEpochSeen: UInt64 = 0
            var lastPTSInEpoch: Double = -1.0
            while true {
                shared.lock.lock()
                let epoch = shared.requestedEpoch
                let finished = shared.doneWriting && shared.doneFlushing
                shared.lock.unlock()

                if epoch != lastEpochSeen {
                    lastEpochSeen = epoch
                    lastPTSInEpoch = -1.0
                }
                if let pts = ring.currentMediaPTS(expectedEpoch: epoch, outputLatencySeconds: 0.0) {
                    XCTAssertFalse(pts.isNaN)
                    XCTAssertGreaterThanOrEqual(pts, Double(epoch) * 10.0 - 0.002)
                    if lastPTSInEpoch >= 0 {
                        XCTAssertGreaterThanOrEqual(pts, lastPTSInEpoch - 0.001, "PTS moved backwards within epoch \(epoch)")
                    }
                    lastPTSInEpoch = pts
                }
                if finished {
                    break
                }
                Thread.sleep(forTimeInterval: 0.0002)
            }
            clockExp.fulfill()
        }

        // Thread 4: Seek-flush coordinator (100 rapid epoch flushes)
        DispatchQueue.global(qos: .userInitiated).async {
            for i in 1...targetFlushes {
                let nextEpoch = UInt64(i + 1)
                ring.requestFlush(epoch: nextEpoch)
                shared.lock.lock()
                shared.requestedEpoch = nextEpoch
                shared.lock.unlock()
                Thread.sleep(forTimeInterval: 0.002)
            }
            shared.lock.lock()
            shared.doneFlushing = true
            shared.lock.unlock()
            flushExp.fulfill()
        }

        wait(for: [producerExp, consumerExp, clockExp, flushExp], timeout: 20.0)
    }

    // MARK: - 3. Rapid Seek Scrub & Playback Rate Chaos

    func testRapidSeekScrubAndPlaybackRateChaos() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let url = dir.appendingPathComponent("long_gop.mp4")
        try generateLongGOPMP4(at: url)

        let session = makeSession(in: dir)
        session.open(url: url, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(session.state, .playing)

        // Ensure initial playback starts cleanly.
        let started = pumpMainRunLoop(until: {
            session.frameForPresentation(atHostTime: CACurrentMediaTime() + 0.0166) != nil
        }, timeout: 3.0)
        XCTAssertTrue(started, "Initial frame was not produced")

        // First verify SyncClock does not snap backward to pre-seek audio PTS on a forward seek while playing.
        session.seek(to: 8.5)
        let seekSnapDeadline = Date().addingTimeInterval(0.6)
        while Date() < seekSnapDeadline {
            _ = session.frameForPresentation(atHostTime: CACurrentMediaTime() + 0.0166)
            let liveTime = session.currentLiveMediaTime()
            XCTAssertGreaterThanOrEqual(
                liveTime, 7.8,
                "SyncClock snapped backward to pre-seek timestamp (\(liveTime)) after forward seek to 8.5s"
            )
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.0166))
        }

        // Simulate 60Hz display link ticks on a background queue while main thread hammers 40 operations over ~4s.
        final class StopFlag: @unchecked Sendable {
            let lock = NSLock()
            var stop = false
        }
        let stopFlag = StopFlag()
        let displayExp = expectation(description: "Display thread stopped")
        DispatchQueue.global(qos: .userInteractive).async {
            while true {
                stopFlag.lock.lock()
                let done = stopFlag.stop
                stopFlag.lock.unlock()
                if done { break }
                _ = session.frameForPresentation(atHostTime: CACurrentMediaTime() + 0.0166)
                Thread.sleep(forTimeInterval: 0.0166)
            }
            displayExp.fulfill()
        }

        let rates: [Double] = [0.5, 1.0, 1.5, 2.0]
        var state = UInt64(0x9E3779B97F4A7C15)
        func nextUnit() -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state >> 32) / Double(UInt32.max)
        }

        var maxSeekDispatchSeconds = 0.0
        for i in 0..<40 {
            let target = nextUnit() * 10.5
            let t0 = CACurrentMediaTime()
            if i % 4 == 0 {
                session.seekRelative((nextUnit() - 0.5) * 4.0)
            } else {
                session.seek(to: target)
            }
            let dispatchElapsed = CACurrentMediaTime() - t0
            maxSeekDispatchSeconds = max(maxSeekDispatchSeconds, dispatchElapsed)
            XCTAssertLessThan(dispatchElapsed, 0.150, "Seek dispatch #\(i) blocked for \(dispatchElapsed)s (>150ms)")

            if i % 7 == 0 {
                session.togglePlayPause()
            }
            if i % 5 == 0 {
                session.setRate(rates[(i / 5) % rates.count])
            }
            if i % 9 == 2 {
                session.toggleABLoop()
            } else if i % 9 == 4 {
                session.clearABLoop()
            }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.095))
        }
        print(String(format: "[STRESS_METRIC] max_seek_dispatch_ms=%.2f", maxSeekDispatchSeconds * 1000.0))

        stopFlag.lock.lock()
        stopFlag.stop = true
        stopFlag.lock.unlock()
        wait(for: [displayExp], timeout: 3.0)

        let closeStart = CACurrentMediaTime()
        session.close()
        let closeElapsed = CACurrentMediaTime() - closeStart
        XCTAssertLessThan(closeElapsed, 2.0, "session.close() took \(closeElapsed)s (>2s)")
    }

    // MARK: - 4. VFR & A/V Sync Drift Bounds

    func testVFRAndAVSyncDriftBounds() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let vfrURL = dir.appendingPathComponent("vfr.mkv")
        try generateVFRMKV(at: vfrURL)

        let session = makeSession(in: dir)
        defer { session.close() }
        session.open(url: vfrURL, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(session.state, .playing)

        var stabilizedOffsets: [Double] = []
        let startTime = CACurrentMediaTime()
        while CACurrentMediaTime() - startTime < 3.6 && session.state == .playing {
            let host = CACurrentMediaTime() + 0.0166
            _ = session.frameForPresentation(atHostTime: host)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.016))

            let elapsed = CACurrentMediaTime() - startTime
            if elapsed >= 0.7 {
                stabilizedOffsets.append(session.stats.avSyncOffsetMs)
            }
        }

        XCTAssertGreaterThan(stabilizedOffsets.count, 30, "Did not collect sufficient post-stabilization A/V samples")
        for offset in stabilizedOffsets {
            XCTAssertLessThanOrEqual(
                abs(offset), 60.0,
                "A/V sync offset exceeded ±60ms bound during VFR playback: \(offset)ms"
            )
        }

        let mid = stabilizedOffsets.count / 2
        let firstHalfMean = stabilizedOffsets[..<mid].reduce(0, +) / Double(mid)
        let secondHalfMean = stabilizedOffsets[mid...].reduce(0, +) / Double(stabilizedOffsets.count - mid)
        let minOffset = stabilizedOffsets.min() ?? 0
        let maxOffset = stabilizedOffsets.max() ?? 0
        print(String(format: "[STRESS_METRIC] vfr_av_sync_min_ms=%.2f max_ms=%.2f drift_ms=%.2f samples=%d", minOffset, maxOffset, secondHalfMean - firstHalfMean, stabilizedOffsets.count))
        XCTAssertLessThan(
            abs(secondHalfMean - firstHalfMean), 35.0,
            "Monotonic A/V sync drift detected across VFR stream: \(firstHalfMean)ms -> \(secondHalfMean)ms"
        )
    }

    // MARK: - 5. Live Track Switching & History Reopen

    func testLiveTrackSwitchingAndHistoryReopen() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let hdrURL = dir.appendingPathComponent("hdr_multi.mkv")
        try generateHDRMultiMKV(at: hdrURL, in: dir)

        let session = makeSession(in: dir)
        session.open(url: hdrURL, autoPlay: true, restoreHistory: false)
        let meta = try XCTUnwrap(session.metadata)
        XCTAssertEqual(meta.audioTracks.count, 2)
        XCTAssertEqual(meta.subtitleTracks.count, 2)

        let audio0 = meta.audioTracks[0].id
        let audio1 = meta.audioTracks[1].id
        let sub0 = meta.subtitleTracks[0].id
        let sub1 = meta.subtitleTracks[1].id

        func assertVideoAndClockAdvance(label: String) {
            final class AdvanceTracker: @unchecked Sendable {
                var maxClockDelta = 0.0
                var sawFrameProgress = false
            }
            let tracker = AdvanceTracker()
            let t0 = session.currentLiveMediaTime()
            let initialPTS = session.frameForPresentation(atHostTime: CACurrentMediaTime() + 0.0166)?.pts
            let ok = pumpMainRunLoop(until: {
                if let frame = session.frameForPresentation(atHostTime: CACurrentMediaTime() + 0.0166) {
                    if let initialPTS, frame.pts > initialPTS + 0.01 {
                        tracker.sawFrameProgress = true
                    } else if initialPTS == nil {
                        tracker.sawFrameProgress = true
                    }
                }
                tracker.maxClockDelta = max(tracker.maxClockDelta, session.currentLiveMediaTime() - t0)
                return tracker.sawFrameProgress && tracker.maxClockDelta > 0.08
            }, timeout: 2.0)
            XCTAssertTrue(
                ok,
                "Playback stalled after \(label) (clockDelta=\(tracker.maxClockDelta), frameProgress=\(tracker.sawFrameProgress))"
            )
        }

        assertVideoAndClockAdvance(label: "initial open")

        // Audio track switches: AC3 -> AAC -> AC3
        session.selectAudioTrack(id: audio1)
        XCTAssertEqual(session.selectedAudioTrackID, audio1)
        assertVideoAndClockAdvance(label: "audio switch to track \(audio1)")

        session.selectAudioTrack(id: audio0)
        XCTAssertEqual(session.selectedAudioTrackID, audio0)
        assertVideoAndClockAdvance(label: "audio switch back to track \(audio0)")

        // Subtitle switches: sub0 -> sub1 -> Off (-1) -> sub0
        session.selectSubtitleTrack(id: sub0)
        XCTAssertEqual(session.selectedSubtitleTrackID, sub0)
        assertVideoAndClockAdvance(label: "subtitle switch to sub 0")

        session.selectSubtitleTrack(id: sub1)
        XCTAssertEqual(session.selectedSubtitleTrackID, sub1)
        assertVideoAndClockAdvance(label: "subtitle switch to sub 1")

        session.selectSubtitleTrack(id: -1)
        XCTAssertEqual(session.selectedSubtitleTrackID, -1)
        assertVideoAndClockAdvance(label: "subtitle switch Off (-1)")

        session.selectSubtitleTrack(id: sub0)
        XCTAssertEqual(session.selectedSubtitleTrackID, sub0)
        assertVideoAndClockAdvance(label: "subtitle switch back to sub 0")

        // Save history with subtitleTrackID = -1 and non-default audioTrackID at position 0.0, then reopen.
        session.selectAudioTrack(id: audio1)
        session.selectSubtitleTrack(id: -1)
        session.seek(to: 0.0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        session.close()
        session.historyStore.saveProgress(
            for: hdrURL,
            position: 0.0,
            duration: meta.duration,
            audioTrackID: audio1,
            subtitleTrackID: -1,
            flushImmediately: true
        )

        session.open(url: hdrURL, autoPlay: true, restoreHistory: true)
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(session.selectedAudioTrackID, audio1)
        XCTAssertEqual(session.selectedSubtitleTrackID, -1)
        assertVideoAndClockAdvance(label: "reopen with restoreHistory=true (sub=-1, altAudio)")
        session.close()
    }

    // MARK: - 6. Concurrent Open/Close & Off-Main Deinit

    func testConcurrentOpenCloseAndOffMainDeinit() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mp4URL = dir.appendingPathComponent("long_gop.mp4")
        let flacURL = dir.appendingPathComponent("clip.flac")
        try generateLongGOPMP4(at: mp4URL)
        try generateAudioFile(at: flacURL, sampleRate: 44_100, codec: "flac")

        // Part A: 10 overlapping open() calls across concurrent background queues + close().
        let session = makeSession(in: dir)
        let group = DispatchGroup()
        for idx in 0..<10 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let target = (idx % 2 == 0) ? mp4URL : flacURL
                session.open(url: target, autoPlay: true, restoreHistory: false)
                group.leave()
            }
        }
        XCTAssertEqual(group.wait(timeout: .now() + 20.0), .success, "Concurrent open calls deadlocked")

        let closeStart = CACurrentMediaTime()
        session.close()
        XCTAssertLessThan(CACurrentMediaTime() - closeStart, 3.0)
        XCTAssertEqual(session.state, .idle)

        // Part B: Create, open, briefly play, and release MediaSession completely on background thread without close().
        final class Holder: @unchecked Sendable {
            var session: MediaSession?
        }
        let deinitDone = expectation(description: "Background create/open/deinit completed")
        DispatchQueue.global(qos: .userInitiated).async {
            let holder = Holder()
            let s = self.makeSession(in: dir)
            s.open(url: flacURL, autoPlay: true, restoreHistory: false)
            DispatchQueue.main.sync {
                XCTAssertEqual(s.state, .playing)
            }
            holder.session = s
            Thread.sleep(forTimeInterval: 0.2)
            holder.session = nil
            deinitDone.fulfill()
        }
        wait(for: [deinitDone], timeout: 10.0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
    }

    // MARK: - 7. Software Decode Triple-Buffering & Scaling Modes on Odd Dimensions

    func testSoftwareDecodeTripleBufferingAndScalingModes() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let oddURL = dir.appendingPathComponent("sw_odd.mkv")
        try generateSwOddMKV(at: oddURL)

        let renderer = try XCTUnwrap(MetalVideoRenderer())
        let expectedSizes = [(642, 362), (322, 182), (321, 181)]
        let modes: [VideoScalingMode] = [.bilinear, .bicubic, .lanczos3]

        for (streamIdx, (expectedW, expectedH)) in expectedSizes.enumerated() {
            let (frames, usedHW) = try decodeVideoFrames(
                url: oddURL,
                streamIndex: streamIdx,
                allowHardware: false,
                targetCount: 30
            )
            XCTAssertFalse(usedHW, "Stream \(streamIdx) must use software decoding when allowHardware=false")
            XCTAssertEqual(frames.count, 30, "Stream \(streamIdx) (\(expectedW)x\(expectedH)) should decode 30 frames")

            for (frameIdx, frame) in frames.enumerated() {
                XCTAssertEqual(frame.width, expectedW)
                XCTAssertEqual(frame.height, expectedH)
                XCTAssertFalse(frame.isHardware)
                let mode = modes[frameIdx % modes.count]

                autoreleasepool {
                    let tex = renderer.renderOffscreen(
                        frame: frame,
                        targetSize: CGSize(width: expectedW * 2, height: expectedH * 2),
                        scalingMode: mode
                    )
                    XCTAssertNotNil(tex, "Failed rendering \(expectedW)x\(expectedH) frame \(frameIdx) in \(mode.shortName)")
                    if let tex {
                        XCTAssertEqual(tex.width, expectedW * 2)
                        XCTAssertEqual(tex.height, expectedH * 2)
                    }
                }
            }
        }
    }

    // MARK: - 8. Audio-Only Playback Loop & EOF

    func testAudioOnlyPlaybackLoopAndEOF() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let flacURL = dir.appendingPathComponent("clip.flac")
        let opusURL = dir.appendingPathComponent("clip.opus")
        try generateAudioFile(at: flacURL, sampleRate: 44_100, codec: "flac", duration: 1.5)
        try generateAudioFile(at: opusURL, sampleRate: 48_000, codec: "libopus", duration: 1.5)

        for audioURL in [flacURL, opusURL] {
            let session = makeSession(in: dir)
            defer { session.close() }

            final class EndCounter: @unchecked Sendable {
                let lock = NSLock()
                var count = 0
            }
            let endedCounter = EndCounter()
            session.onPlaybackEnded = {
                endedCounter.lock.lock()
                endedCounter.count += 1
                endedCounter.lock.unlock()
            }

            session.open(url: audioURL, autoPlay: true, restoreHistory: false)
            XCTAssertEqual(session.state, .playing, "\(audioURL.lastPathComponent) should enter .playing")
            XCTAssertEqual(session.metadata?.videoTracks.count, 0)
            XCTAssertEqual(session.metadata?.audioTracks.count, 1)

            // Verify time advances and mark A-B loop [~0.2s, ~0.7s].
            session.seek(to: 0.2)
            _ = pumpMainRunLoop(until: { session.currentLiveMediaTime() >= 0.2 }, timeout: 1.5)
            session.toggleABLoop() // mark A
            XCTAssertNotNil(session.loopStart)

            let reachedB = pumpMainRunLoop(until: { session.currentLiveMediaTime() >= 0.7 }, timeout: 2.0)
            XCTAssertTrue(reachedB, "\(audioURL.lastPathComponent) clock failed to advance past 0.7s")
            session.toggleABLoop() // mark B -> wraps back near A
            XCTAssertNotNil(session.loopEnd)

            // Observe loop active for 0.8s without reaching EOF prematurely.
            var wrappedNearA = false
            let loopStart = session.loopStart ?? 0.2
            let loopWindowDeadline = Date().addingTimeInterval(0.9)
            while Date() < loopWindowDeadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.03))
                XCTAssertEqual(session.state, .playing, "A-B loop ended unexpectedly on \(audioURL.lastPathComponent)")
                if session.currentLiveMediaTime() <= loopStart + 0.35 {
                    wrappedNearA = true
                }
            }
            XCTAssertTrue(wrappedNearA, "\(audioURL.lastPathComponent) did not wrap cleanly to A-B loop start")

            session.clearABLoop()
            XCTAssertNil(session.loopStart)
            XCTAssertNil(session.loopEnd)

            let ended = pumpMainRunLoop(until: {
                endedCounter.lock.lock()
                let c = endedCounter.count
                endedCounter.lock.unlock()
                return session.state == .ended && c == 1
            }, timeout: 4.0)
            XCTAssertTrue(ended, "\(audioURL.lastPathComponent) did not reach .ended and fire onPlaybackEnded within 4s")
        }
    }

    // MARK: - 9. Corrupted & Video-Only Media Resilience

    func testCorruptedAndVideoOnlyMediaResilience() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let validMKV = dir.appendingPathComponent("valid_src.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=640x360:r=24:d=2",
            "-c:v", "ffv1",
            validMKV.path
        ])

        // 1. Truncated MKV (first 32 KB of valid MKV).
        let truncatedMKV = dir.appendingPathComponent("truncated.mkv")
        let fullData = try Data(contentsOf: validMKV)
        try fullData.prefix(32 * 1024).write(to: truncatedMKV)

        // 2. Random garbage .mp4 (64 KB deterministic bytes).
        let garbageMP4 = dir.appendingPathComponent("garbage.mp4")
        var rng = UInt64(0xCAFEBABE12345678)
        var garbageBytes = [UInt8](repeating: 0, count: 64 * 1024)
        for i in 0..<garbageBytes.count {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            garbageBytes[i] = UInt8((rng >> 56) & 0xFF)
        }
        try Data(garbageBytes).write(to: garbageMP4)

        // 3. Video-only MP4 (no audio stream).
        let videoOnlyMP4 = dir.appendingPathComponent("video_only.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=640x360:r=24:d=2",
            "-an", "-c:v", "libx264", "-preset", "ultrafast",
            videoOnlyMP4.path
        ])

        // Corrupted files must transition cleanly to .failed without crashing or hanging.
        for badURL in [truncatedMKV, garbageMP4] {
            let session = makeSession(in: dir)
            session.open(url: badURL, autoPlay: true, restoreHistory: false)
            if case .failed(let message) = session.state {
                XCTAssertFalse(message.isEmpty)
            } else {
                XCTFail("Expected .failed state for corrupted file \(badURL.lastPathComponent), got \(session.state)")
            }
            let t0 = CACurrentMediaTime()
            session.close()
            XCTAssertLessThan(CACurrentMediaTime() - t0, 1.0)
        }

        // Video-only MP4 must play cleanly to .ended and trigger onPlaybackEnded.
        let session = makeSession(in: dir)
        defer { session.close() }
        final class EndedFlag: @unchecked Sendable {
            let lock = NSLock()
            var ended = false
        }
        let endedFlag = EndedFlag()
        let endedExp = expectation(description: "Video-only playback ended callback fired")
        session.onPlaybackEnded = {
            endedFlag.lock.lock()
            endedFlag.ended = true
            endedFlag.lock.unlock()
            endedExp.fulfill()
        }

        session.open(url: videoOnlyMP4, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(session.metadata?.videoTracks.count, 1)
        XCTAssertEqual(session.metadata?.audioTracks.count, 0)

        let stopPump = expectation(description: "Video-only finished")
        DispatchQueue.global(qos: .userInteractive).async {
            let deadline = Date().addingTimeInterval(6.0)
            while Date() < deadline {
                endedFlag.lock.lock()
                let isEnded = endedFlag.ended
                endedFlag.lock.unlock()
                if isEnded { break }
                _ = session.frameForPresentation(atHostTime: CACurrentMediaTime() + 0.0166)
                Thread.sleep(forTimeInterval: 0.016)
            }
            stopPump.fulfill()
        }

        wait(for: [stopPump, endedExp], timeout: 7.0)
        XCTAssertEqual(session.state, .ended)
    }

    // MARK: - 10. 4K HDR10 Memory, Shader Cost, and Sync Profiling

    func test4KHDR10ProfilingMetrics() throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let hdr4KURL = dir.appendingPathComponent("hdr10_3840x2160_ac3.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=3840x2160:r=24:d=13,format=p010le",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=13",
            "-map", "0:v", "-map", "1:a",
            "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-b:v", "14M",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
            "-bsf:v", "hevc_metadata=colour_primaries=9:transfer_characteristics=16:matrix_coefficients=9",
            "-c:a", "ac3", "-ac", "6", "-b:a", "384k",
            hdr4KURL.path
        ])

        let hdr1080URL = dir.appendingPathComponent("hdr10_1920x1080.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=1920x1080:r=24:d=1,format=p010le",
            "-c:v", "hevc_videotoolbox", "-profile:v", "main10", "-b:v", "8M",
            "-color_primaries", "bt2020", "-color_trc", "smpte2084", "-colorspace", "bt2020nc",
            "-bsf:v", "hevc_metadata=colour_primaries=9:transfer_characteristics=16:matrix_coefficients=9",
            hdr1080URL.path
        ])

        let renderer = try XCTUnwrap(MetalVideoRenderer())
        let target4KSize = CGSize(width: 3840, height: 2160)
        let reusableTarget = try XCTUnwrap(
            renderer.makeOffscreenTargetTexture(width: 3840, height: 2160, storageMode: .shared)
        )

        // 1. Memory creep across 300 continuous 4K HDR10 VideoToolbox decode + Metal render frames (reusing target texture).
        var sample4KFrame: DecodedVideoFrame?
        var rssFrame10: UInt64 = 0
        var rssFrame150: UInt64 = 0
        var rssFrame300: UInt64 = 0

        do {
            let demuxer = Demuxer()
            _ = try demuxer.open(url: hdr4KURL)
            let vStream = try XCTUnwrap(demuxer.streamPointer(at: demuxer.activeVideoStreamIndex))
            let decoder = VideoDecoder(packetQueue: demuxer.videoPacketQueue, frameQueue: VideoFrameQueue(capacity: 5))
            try decoder.configure(stream: vStream, epoch: demuxer.videoPacketQueue.epoch, allowHardware: true)
            XCTAssertTrue(decoder.usingHardwareDecode)

            demuxer.startReading()
            decoder.start()
            defer {
                decoder.beginStop()
                demuxer.beginClose()
                decoder.finishStop()
                demuxer.finishClose()
            }

            var rendered = 0
            let deadline = Date().addingTimeInterval(35.0)
            while rendered < 300 && Date() < deadline {
                guard let frame = decoder.frameQueue.popBlocking(timeout: 0.5) else {
                    XCTAssertFalse(decoder.frameQueue.reachedEOF, "Unexpected EOF at frame \(rendered)")
                    continue
                }
                if sample4KFrame == nil && rendered == 5 {
                    sample4KFrame = frame
                }
                autoreleasepool {
                    let result = renderer.renderOffscreenWithTimings(
                        frame: frame,
                        targetSize: target4KSize,
                        edrHeadroom: 2.0,
                        scalingMode: .lanczos3,
                        into: reusableTarget
                    )
                    XCTAssertNotNil(result)
                }
                rendered += 1
                if rendered == 10 {
                    rssFrame10 = currentResidentMemoryBytes()
                } else if rendered == 150 {
                    rssFrame150 = currentResidentMemoryBytes()
                } else if rendered == 300 {
                    rssFrame300 = currentResidentMemoryBytes()
                }
            }
            XCTAssertEqual(rendered, 300, "Must decode and render 300 consecutive 4K HDR10 frames")
        }

        let rss10MB = Double(rssFrame10) / (1024.0 * 1024.0)
        let rss150MB = Double(rssFrame150) / (1024.0 * 1024.0)
        let rss300MB = Double(rssFrame300) / (1024.0 * 1024.0)
        let delta10To150MB = (Double(rssFrame150) - Double(rssFrame10)) / (1024.0 * 1024.0)
        let delta150To300MB = (Double(rssFrame300) - Double(rssFrame150)) / (1024.0 * 1024.0)
        let delta10To300MB = (Double(rssFrame300) - Double(rssFrame10)) / (1024.0 * 1024.0)
        print(String(
            format: "[PROFILE_RSS] f10_mb=%.2f f150_mb=%.2f f300_mb=%.2f delta_10_150_mb=%+.2f delta_150_300_mb=%+.2f delta_10_300_mb=%+.2f asan=%d",
            rss10MB, rss150MB, rss300MB, delta10To150MB, delta150To300MB, delta10To300MB, Self.isAddressSanitizerActive ? 1 : 0
        ))
        // ASan's ~256 MB allocator quarantine retains freed heap blocks by design across 300 4K frames.
        if !Self.isAddressSanitizerActive {
            XCTAssertLessThan(delta10To300MB, 64.0)
        }

        // 2. Pure Metal shader frame times (GPU execution via gpuStartTime/gpuEndTime + CPU encode time)
        // reusing a single 3840x2160 rgba16Float target texture after full GPU clock + PSO warm-up.
        let (frames1080, hw1080) = try decodeVideoFrames(url: hdr1080URL, allowHardware: true, targetCount: 4)
        XCTAssertTrue(hw1080)
        let frame1080 = try XCTUnwrap(frames1080.last)
        let frame4K = try XCTUnwrap(sample4KFrame)

        // Global GPU clock & pipeline warm-up across all scaling modes BEFORE timing any case.
        for _ in 0..<8 {
            for mode in VideoScalingMode.allCases {
                autoreleasepool {
                    _ = renderer.renderOffscreenWithTimings(
                        frame: frame1080, targetSize: target4KSize, edrHeadroom: 2.0, scalingMode: mode, into: reusableTarget
                    )
                    _ = renderer.renderOffscreenWithTimings(
                        frame: frame4K, targetSize: target4KSize, edrHeadroom: 2.0, scalingMode: mode, into: reusableTarget
                    )
                }
            }
        }

        func measureRenderTimes(
            frame: DecodedVideoFrame,
            targetSize: CGSize,
            mode: VideoScalingMode,
            warmup: Int = 5,
            iterations: Int = 60
        ) -> (gpuAvgMs: Double, gpuP95Ms: Double, cpuAvgMs: Double, cpuP95Ms: Double) {
            for _ in 0..<warmup {
                autoreleasepool {
                    _ = renderer.renderOffscreenWithTimings(
                        frame: frame, targetSize: targetSize, edrHeadroom: 2.0, scalingMode: mode, into: reusableTarget
                    )
                }
            }
            var gpuSamplesMs: [Double] = []
            var cpuSamplesMs: [Double] = []
            gpuSamplesMs.reserveCapacity(iterations)
            cpuSamplesMs.reserveCapacity(iterations)
            for _ in 0..<iterations {
                autoreleasepool {
                    if let res = renderer.renderOffscreenWithTimings(
                        frame: frame, targetSize: targetSize, edrHeadroom: 2.0, scalingMode: mode, into: reusableTarget
                    ) {
                        gpuSamplesMs.append(res.gpuMs)
                        cpuSamplesMs.append(res.cpuEncodeMs)
                    } else {
                        XCTFail("renderOffscreenWithTimings returned nil")
                    }
                }
            }
            let sortedGpu = gpuSamplesMs.sorted()
            let sortedCpu = cpuSamplesMs.sorted()
            let gpuAvg = gpuSamplesMs.reduce(0, +) / Double(max(1, gpuSamplesMs.count))
            let cpuAvg = cpuSamplesMs.reduce(0, +) / Double(max(1, cpuSamplesMs.count))
            let gpuP95Idx = min(sortedGpu.count - 1, max(0, Int(ceil(Double(sortedGpu.count) * 0.95)) - 1))
            let cpuP95Idx = min(sortedCpu.count - 1, max(0, Int(ceil(Double(sortedCpu.count) * 0.95)) - 1))
            return (gpuAvg, sortedGpu[gpuP95Idx], cpuAvg, sortedCpu[cpuP95Idx])
        }

        for mode in VideoScalingMode.allCases {
            let effUp = MetalVideoRenderer.effectiveScalingMode(
                mode, videoWidth: frame1080.width, videoHeight: frame1080.height,
                drawableWidth: target4KSize.width, drawableHeight: target4KSize.height, aspectRatioMode: .original
            )
            let upStats = measureRenderTimes(frame: frame1080, targetSize: target4KSize, mode: mode)
            print(String(
                format: "[PROFILE_SHADER] case=upscale_1080p_to_4k mode=%@ effective=%@ gpu_avg_ms=%.3f gpu_p95_ms=%.3f cpu_avg_ms=%.3f cpu_p95_ms=%.3f",
                mode.shortName, effUp.shortName, upStats.gpuAvgMs, upStats.gpuP95Ms, upStats.cpuAvgMs, upStats.cpuP95Ms
            ))

            let effNative = MetalVideoRenderer.effectiveScalingMode(
                mode, videoWidth: frame4K.width, videoHeight: frame4K.height,
                drawableWidth: target4KSize.width, drawableHeight: target4KSize.height, aspectRatioMode: .original
            )
            let nativeStats = measureRenderTimes(frame: frame4K, targetSize: target4KSize, mode: mode)
            XCTAssertEqual(effNative, .bilinear, "1:1 4K must bypass multi-tap scaling for \(mode.shortName)")
            print(String(
                format: "[PROFILE_SHADER] case=native_4k_1to1 mode=%@ effective=%@ gpu_avg_ms=%.3f gpu_p95_ms=%.3f cpu_avg_ms=%.3f cpu_p95_ms=%.3f",
                mode.shortName, effNative.shortName, nativeStats.gpuAvgMs, nativeStats.gpuP95Ms, nativeStats.cpuAvgMs, nativeStats.cpuP95Ms
            ))
        }

        // Verify 1:1 native pixel equivalence between bilinear, bicubic, and lanczos3.
        let base4K = try XCTUnwrap(renderer.renderOffscreen(frame: frame4K, targetSize: target4KSize, edrHeadroom: 2.0, scalingMode: .bilinear))
        let bicubic4K = try XCTUnwrap(renderer.renderOffscreen(frame: frame4K, targetSize: target4KSize, edrHeadroom: 2.0, scalingMode: .bicubic))
        let lanczos4K = try XCTUnwrap(renderer.renderOffscreen(frame: frame4K, targetSize: target4KSize, edrHeadroom: 2.0, scalingMode: .lanczos3))
        let pxBase = readFloat16Pixels(from: base4K)
        let pxBicubic = readFloat16Pixels(from: bicubic4K)
        let pxLanczos = readFloat16Pixels(from: lanczos4K)
        var maxBicubicDiff: Float = 0
        var maxLanczosDiff: Float = 0
        for i in stride(from: 0, to: pxBase.count, by: 1) {
            let baseVal = Float(pxBase[i])
            maxBicubicDiff = max(maxBicubicDiff, abs(baseVal - Float(pxBicubic[i])))
            maxLanczosDiff = max(maxLanczosDiff, abs(baseVal - Float(pxLanczos[i])))
        }
        print(String(format: "[PROFILE_BYPASS] native_4k_max_diff_bicubic=%.6f native_4k_max_diff_lanczos=%.6f", maxBicubicDiff, maxLanczosDiff))
        XCTAssertEqual(maxBicubicDiff, 0.0, accuracy: 1e-4)
        XCTAssertEqual(maxLanczosDiff, 0.0, accuracy: 1e-4)

        // 3. 6-second continuous 4K HDR10 + 5.1 AC3 playback sync & drops run.
        let session = makeSession(in: dir)
        defer { session.close() }
        session.open(url: hdr4KURL, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(session.state, .playing)

        var allOffsets: [Double] = []
        var stabilizedOffsets: [Double] = []
        let runStart = CACurrentMediaTime()
        while (CACurrentMediaTime() - runStart) < 6.0 && session.state == .playing {
            let host = CACurrentMediaTime() + 0.0166
            _ = session.frameForPresentation(atHostTime: host)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.016))
            let elapsed = CACurrentMediaTime() - runStart
            let offset = session.stats.avSyncOffsetMs
            allOffsets.append(offset)
            if elapsed >= 0.5 {
                stabilizedOffsets.append(offset)
            }
        }

        let finalStats = session.stats
        let allMin = allOffsets.min() ?? 0
        let allMax = allOffsets.max() ?? 0
        let allMean = allOffsets.isEmpty ? 0 : allOffsets.reduce(0, +) / Double(allOffsets.count)
        let stabMin = stabilizedOffsets.min() ?? 0
        let stabMax = stabilizedOffsets.max() ?? 0
        let stabMean = stabilizedOffsets.isEmpty ? 0 : stabilizedOffsets.reduce(0, +) / Double(stabilizedOffsets.count)
        print(String(
            format: "[PROFILE_SYNC] all_min_ms=%.2f all_max_ms=%.2f all_mean_ms=%.2f stab_min_ms=%.2f stab_max_ms=%.2f stab_mean_ms=%.2f dropped_frames=%llu samples=%d",
            allMin, allMax, allMean, stabMin, stabMax, stabMean, finalStats.droppedFrames, stabilizedOffsets.count
        ))
        XCTAssertGreaterThan(stabilizedOffsets.count, 50)
    }
}
