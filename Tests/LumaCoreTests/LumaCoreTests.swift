import CFFmpeg
import Foundation
import Metal
import XCTest
@testable import LumaCore

final class LumaCoreTests: XCTestCase {
    func testAudioRingBufferWraparoundAndDeinterleave() {
        let ring = SPSCAudioRingBuffer(capacityFrames: 16, channels: 2, sampleRate: 48_000)

        var firstBatch: [Float] = []
        for i in 0..<12 {
            firstBatch.append(Float(i))
            firstBatch.append(Float(i) * -1.0)
        }

        let written1 = firstBatch.withUnsafeBufferPointer {
            ring.write(samples: $0.baseAddress!, frameCount: 12, chunkEndPTS: 1.0)
        }
        XCTAssertEqual(written1, 12)
        XCTAssertEqual(ring.availableToReadFrames, 12)

        var left = [Float](repeating: 99, count: 8)
        var right = [Float](repeating: 99, count: 8)
        let read1 = left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 8)
            }
        }
        XCTAssertEqual(read1, 8)
        XCTAssertEqual(left, (0..<8).map { Float($0) })
        XCTAssertEqual(right, (0..<8).map { Float($0) * -1.0 })

        // Write 10 more frames -> wraps around index 16!
        var secondBatch: [Float] = []
        for i in 12..<22 {
            secondBatch.append(Float(i))
            secondBatch.append(Float(i) + 100.0)
        }
        let written2 = secondBatch.withUnsafeBufferPointer {
            ring.write(samples: $0.baseAddress!, frameCount: 10, chunkEndPTS: 2.0)
        }
        XCTAssertEqual(written2, 10)
        XCTAssertEqual(ring.availableToReadFrames, 14)

        // Read 16 frames (14 real + 2 zero-filled underrun)
        var left2 = [Float](repeating: -1, count: 16)
        var right2 = [Float](repeating: -1, count: 16)
        let read2 = left2.withUnsafeMutableBufferPointer { lBuf in
            right2.withUnsafeMutableBufferPointer { rBuf in
                ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 16)
            }
        }
        XCTAssertEqual(read2, 14)
        XCTAssertEqual(Array(left2[0..<14]), (8..<22).map { Float($0) })
        XCTAssertEqual(left2[14], 0.0)
        XCTAssertEqual(left2[15], 0.0)
        XCTAssertEqual(right2[14], 0.0)
        XCTAssertEqual(right2[15], 0.0)
    }

    func testAudioRingBufferConcurrentStress() {
        let ring = SPSCAudioRingBuffer(capacityFrames: 4096, channels: 2, sampleRate: 48_000)
        let totalFrames = 120_000
        let chunkFrames = 256

        let producerDone = expectation(description: "producer finished")
        let consumerDone = expectation(description: "consumer finished")

        DispatchQueue.global(qos: .userInitiated).async {
            var produced = 0
            var buf = [Float](repeating: 0, count: chunkFrames * 2)
            while produced < totalFrames {
                let n = min(chunkFrames, totalFrames - produced)
                for i in 0..<n {
                    let val = Float(produced + i)
                    buf[i * 2] = val
                    buf[i * 2 + 1] = -val
                }
                let wrote = buf.withUnsafeBufferPointer {
                    ring.write(samples: $0.baseAddress!, frameCount: n, chunkEndPTS: Double(produced + n) / 48_000.0)
                }
                produced += wrote
                if wrote == 0 {
                    Thread.sleep(forTimeInterval: 0.0005)
                }
            }
            producerDone.fulfill()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            var consumed = 0
            var out = [Float](repeating: 0, count: chunkFrames * 2)
            while consumed < totalFrames {
                let n = min(chunkFrames, totalFrames - consumed)
                let read = out.withUnsafeMutableBufferPointer {
                    ring.readInterleaved(into: $0.baseAddress!, frameCount: n)
                }
                if read > 0 {
                    for i in 0..<read {
                        let expected = Float(consumed + i)
                        XCTAssertEqual(out[i * 2], expected)
                        XCTAssertEqual(out[i * 2 + 1], -expected)
                    }
                    consumed += read
                } else {
                    Thread.sleep(forTimeInterval: 0.0005)
                }
            }
            consumerDone.fulfill()
        }

        wait(for: [producerDone, consumerDone], timeout: 10.0)
    }

    func testSyncClockBehavior() {
        let clock = SyncClock()
        let t0: CFTimeInterval = 100.0
        clock.reset(to: 10.0, paused: false, hostTime: t0)
        XCTAssertEqual(clock.currentMediaTime(atHostTime: t0 + 1.5), 11.5, accuracy: 0.0001)

        clock.setRate(2.0, hostTime: t0 + 1.5)
        XCTAssertEqual(clock.currentMediaTime(atHostTime: t0 + 2.5), 13.5, accuracy: 0.0001)

        clock.setPaused(true, hostTime: t0 + 2.5)
        XCTAssertEqual(clock.currentMediaTime(atHostTime: t0 + 10.0), 13.5, accuracy: 0.0001)
    }

    func testSubtitleParserAndRasterizer() {
        let srt = """
        1
        00:00:01,500 --> 00:00:04,250
        <i>Hello</i> Apple Silicon!

        2
        00:01:05,000 --> 00:01:08,500
        {\\an8}Second line test
        """

        let cues = SubtitleParser.parse(content: srt)
        XCTAssertEqual(cues.count, 2)
        XCTAssertEqual(cues[0].startTime, 1.5, accuracy: 0.001)
        XCTAssertEqual(cues[0].endTime, 4.25, accuracy: 0.001)
        XCTAssertEqual(cues[0].text, "Hello Apple Silicon!")
        XCTAssertEqual(cues[1].startTime, 65.0, accuracy: 0.001)
        XCTAssertEqual(cues[1].text, "Second line test")

        for fontStyle in SubtitleFontStyle.allCases {
            for bgStyle in SubtitleBackgroundStyle.allCases {
                let bmp = SubtitleRasterizer.render(
                    text: cues[0].text,
                    maxWidth: 1280,
                    fontSize: 32,
                    fontStyle: fontStyle,
                    backgroundStyle: bgStyle
                )
                XCTAssertNotNil(bmp)
                if let bmp {
                    XCTAssertGreaterThan(bmp.width, 64)
                    XCTAssertGreaterThan(bmp.height, 24)
                    XCTAssertTrue(bmp.rgbaBytes.contains(where: { $0 > 0 }))
                }
            }
        }
    }

    func testEndToEndVideoToolboxDecodeAndMetalOffscreenRender() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_test_\(UUID().uuidString).mp4")
        let historyStoreURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_hist_e2e_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: historyStoreURL)
        }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=30:duration=2",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:v", "h264_videotoolbox", "-b:v", "1M",
            "-c:a", "aac", "-b:a", "128k",
            tempURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0, "ffmpeg failed to generate synthetic MP4")

        // 1. Verify Demuxer + VideoDecoder + Zero-Copy MetalVideoRenderer
        let demuxer = Demuxer()
        let meta = try demuxer.open(url: tempURL)
        XCTAssertGreaterThan(meta.duration, 1.5)
        XCTAssertEqual(meta.videoTracks.first?.width, 640)
        XCTAssertEqual(meta.videoTracks.first?.height, 360)
        XCTAssertEqual(meta.audioTracks.count, 1)

        let vStreamIdx = demuxer.activeVideoStreamIndex
        XCTAssertGreaterThanOrEqual(vStreamIdx, 0)
        let vStream = try XCTUnwrap(demuxer.streamPointer(at: vStreamIdx))

        let decoder = VideoDecoder(packetQueue: demuxer.videoPacketQueue)
        let epoch = demuxer.videoPacketQueue.epoch
        try decoder.configure(stream: vStream, epoch: epoch, allowHardware: true)
        demuxer.startReading()
        decoder.start()

        let decodedFrame = try XCTUnwrap(decoder.frameQueue.popBlocking(timeout: 3.0))
        XCTAssertEqual(decodedFrame.width, 640)
        XCTAssertEqual(decodedFrame.height, 360)
        XCTAssertTrue(decodedFrame.isHardware, "Expected VideoToolbox hardware decoding on Apple Silicon")

        let renderer = try XCTUnwrap(MetalVideoRenderer())
        let cue = SubtitleCue(startTime: 0, endTime: 5, text: "Test Subtitle")
        let renderedTex = try XCTUnwrap(renderer.renderOffscreen(frame: decodedFrame, subtitleCue: cue, edrHeadroom: 2.0))
        XCTAssertEqual(renderedTex.width, 640)
        XCTAssertEqual(renderedTex.height, 360)
        XCTAssertEqual(renderedTex.pixelFormat, .rgba16Float)

        // Verify GPU produced non-black rendered pixels in rgba16Float buffer
        var pixelBytes = [UInt16](repeating: 0, count: 640 * 360 * 4)
        pixelBytes.withUnsafeMutableBytes { raw in
            renderedTex.getBytes(
                raw.baseAddress!,
                bytesPerRow: 640 * 4 * MemoryLayout<UInt16>.stride,
                from: MTLRegionMake2D(0, 0, 640, 360),
                mipmapLevel: 0
            )
        }
        let hasBrightPixel = pixelBytes.contains(where: { $0 > 0 && $0 != 0x3C00 }) // non-zero RGB beyond alpha=1.0
        XCTAssertTrue(hasBrightPixel)

        decoder.stop()
        demuxer.close()

        // 2. Verify MediaSession lifecycle (open -> rapid fast-forward/rewind -> frame step -> close)
        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: historyStoreURL))
        session.open(url: tempURL, autoPlay: true)
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(session.metadata?.videoTracks.first?.width, 640)
        XCTAssertEqual(session.recentFiles.first?.url.standardizedFileURL, tempURL.standardizedFileURL)

        for _ in 0..<5 {
            session.seekRelative(0.5)
            Thread.sleep(forTimeInterval: 0.03)
        }
        session.seekRelative(-1.0)
        Thread.sleep(forTimeInterval: 0.15)
        session.pause()
        XCTAssertEqual(session.state, .paused)

        session.stepForwardFrame()
        XCTAssertGreaterThanOrEqual(session.currentTime, 0.0)
        session.close()
        XCTAssertEqual(session.state, .idle)
    }

    func testHDR10HEVCVideoToolboxAndSoftwarePlanarRender() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let hdrURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_hdr10_\(UUID().uuidString).mkv")
        defer { try? FileManager.default.removeItem(at: hdrURL) }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=1",
            "-pix_fmt", "yuv420p10le",
            "-c:v", "libx265",
            "-x265-params", "colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc",
            "-color_primaries", "bt2020",
            "-color_trc", "smpte2084",
            "-colorspace", "bt2020nc",
            hdrURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0, "ffmpeg failed to generate HDR10 HEVC MKV")

        let renderer = try XCTUnwrap(MetalVideoRenderer())

        // A. Hardware VideoToolbox 10-bit P010 HDR path
        let hwDemuxer = Demuxer()
        _ = try hwDemuxer.open(url: hdrURL)
        let hwStream = try XCTUnwrap(hwDemuxer.streamPointer(at: hwDemuxer.activeVideoStreamIndex))
        let hwDecoder = VideoDecoder(packetQueue: hwDemuxer.videoPacketQueue)
        try hwDecoder.configure(stream: hwStream, epoch: hwDemuxer.videoPacketQueue.epoch, allowHardware: true)
        hwDemuxer.startReading()
        hwDecoder.start()

        let hwFrame = try XCTUnwrap(hwDecoder.frameQueue.popBlocking(timeout: 3.0))
        XCTAssertTrue(hwFrame.colorInfo.isHDR)
        XCTAssertEqual(hwFrame.colorInfo.transfer, .pq)
        XCTAssertTrue(hwFrame.colorInfo.isWideGamutBT2020)

        let sdrToneMapped = try XCTUnwrap(renderer.renderOffscreen(frame: hwFrame, edrHeadroom: 1.0))
        let edrRendered = try XCTUnwrap(renderer.renderOffscreen(frame: hwFrame, edrHeadroom: 4.0))
        XCTAssertEqual(sdrToneMapped.pixelFormat, .rgba16Float)
        XCTAssertEqual(edrRendered.pixelFormat, .rgba16Float)

        hwDecoder.stop()
        hwDemuxer.close()

        // B. Software 10-bit planar yuv420p10le path (bitScale = 65535/1023)
        let swDemuxer = Demuxer()
        _ = try swDemuxer.open(url: hdrURL)
        let swStream = try XCTUnwrap(swDemuxer.streamPointer(at: swDemuxer.activeVideoStreamIndex))
        let swDecoder = VideoDecoder(packetQueue: swDemuxer.videoPacketQueue)
        try swDecoder.configure(stream: swStream, epoch: swDemuxer.videoPacketQueue.epoch, allowHardware: false)
        swDemuxer.startReading()
        swDecoder.start()

        let swFrame = try XCTUnwrap(swDecoder.frameQueue.popBlocking(timeout: 3.0))
        XCTAssertFalse(swFrame.isHardware)
        XCTAssertEqual(swFrame.bitDepth, 10)
        let swTex = try XCTUnwrap(renderer.renderOffscreen(frame: swFrame, edrHeadroom: 1.0))
        var swPixels = [UInt16](repeating: 0, count: 320 * 180 * 4)
        swPixels.withUnsafeMutableBytes { raw in
            swTex.getBytes(
                raw.baseAddress!,
                bytesPerRow: 320 * 4 * MemoryLayout<UInt16>.stride,
                from: MTLRegionMake2D(0, 0, 320, 180),
                mipmapLevel: 0
            )
        }
        XCTAssertTrue(swPixels.contains(where: { $0 > 0 && $0 != 0x3C00 }))

        swDecoder.stop()
        swDemuxer.close()
    }

    func testLanczosUpscalingBitmapSubtitleAndThumbnailGenerator() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_phase2_\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=2",
            "-c:v", "h264_videotoolbox", "-b:v", "1M",
            tempURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        // 1. ThumbnailGenerator sync + async
        let thumbGen = ThumbnailGenerator()
        let syncImage = thumbGen.generateSync(url: tempURL, at: 1.0, targetWidth: 240)
        XCTAssertNotNil(syncImage)
        XCTAssertEqual(Int(syncImage?.size.width ?? 0), 240)

        let asyncExp = expectation(description: "async thumbnail")
        thumbGen.open(url: tempURL, targetWidth: 240)
        thumbGen.requestThumbnail(at: 0.5) { _, img in
            XCTAssertNotNil(img)
            asyncExp.fulfill()
        }
        wait(for: [asyncExp], timeout: 3.0)
        thumbGen.close()

        // 2. FFmpeg AVSubtitleRect bitmap -> premultiplied RGBA conversion + Lanczos-3 2x Metal upscale
        var palette: [UInt32] = [0x00000000, 0xFFFFFFFF]
        var indices = [UInt8](repeating: 1, count: 16 * 8)
        var rgba = [UInt8](repeating: 0, count: 16 * 8 * 4)
        let convResult: Int32 = palette.withUnsafeMutableBufferPointer { palBuf in
            indices.withUnsafeMutableBufferPointer { idxBuf in
                rgba.withUnsafeMutableBufferPointer { outBuf in
                    var rect = AVSubtitleRect()
                    rect.x = 40
                    rect.y = 300
                    rect.w = 16
                    rect.h = 8
                    rect.type = SUBTITLE_BITMAP
                    rect.data.0 = idxBuf.baseAddress
                    rect.data.1 = UnsafeMutableRawPointer(palBuf.baseAddress!).assumingMemoryBound(to: UInt8.self)
                    rect.linesize.0 = 16
                    return ff_subtitle_bitmap_to_rgba(&rect, outBuf.baseAddress!, 16 * 4)
                }
            }
        }
        XCTAssertEqual(convResult, 0)
        XCTAssertEqual(Array(rgba[0..<4]), [255, 255, 255, 255])

        let bitmapPayload = SubtitleBitmapPayload(
            width: 16,
            height: 8,
            normalizedX: 0.25,
            normalizedY: 0.75,
            normalizedWidth: 0.5,
            normalizedHeight: 0.2,
            rgbaBytes: rgba
        )
        let bitmapCue = SubtitleCue(startTime: 0, endTime: 5, text: "", bitmap: bitmapPayload)

        let demuxer = Demuxer()
        _ = try demuxer.open(url: tempURL)
        let vStream = try XCTUnwrap(demuxer.streamPointer(at: demuxer.activeVideoStreamIndex))
        let decoder = VideoDecoder(packetQueue: demuxer.videoPacketQueue)
        try decoder.configure(stream: vStream, epoch: demuxer.videoPacketQueue.epoch, allowHardware: true)
        demuxer.startReading()
        decoder.start()

        let frame = try XCTUnwrap(decoder.frameQueue.popBlocking(timeout: 3.0))
        let renderer = try XCTUnwrap(MetalVideoRenderer())
        for mode in VideoScalingMode.allCases {
            let upscaled = try XCTUnwrap(
                renderer.renderOffscreen(
                    frame: frame,
                    subtitleCue: bitmapCue,
                    targetSize: CGSize(width: 1280, height: 720),
                    edrHeadroom: 1.0,
                    scalingMode: mode
                )
            )
            XCTAssertEqual(upscaled.width, 1280)
            XCTAssertEqual(upscaled.height, 720)
        }

        decoder.stop()
        demuxer.close()
    }

    func testPlaybackHistoryStoreAndAutoResume() throws {
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_history_\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: storeURL) }

        let mediaURL = FileManager.default.temporaryDirectory.appendingPathComponent("sample_movie.mkv")
        let secondMediaURL = FileManager.default.temporaryDirectory.appendingPathComponent("second_clip.mp4")
        let missingURL = FileManager.default.temporaryDirectory.appendingPathComponent("deleted_clip.mkv")
        FileManager.default.createFile(atPath: mediaURL.path, contents: Data())
        FileManager.default.createFile(atPath: secondMediaURL.path, contents: Data())
        defer {
            try? FileManager.default.removeItem(at: mediaURL)
            try? FileManager.default.removeItem(at: secondMediaURL)
        }

        let store1 = PlaybackHistoryStore(storeURL: storeURL)
        store1.saveProgress(
            for: mediaURL,
            position: 42.5,
            duration: 120.0,
            audioTrackID: 2,
            subtitleTrackID: 3,
            scalingMode: .lanczos3
        )
        Thread.sleep(forTimeInterval: 0.01)
        store1.saveProgress(for: secondMediaURL, position: 15.0, duration: 60.0)
        Thread.sleep(forTimeInterval: 0.01)
        store1.saveProgress(for: missingURL, position: 10.0, duration: 50.0)

        let store2 = PlaybackHistoryStore(storeURL: storeURL)
        XCTAssertEqual(store2.resumePosition(for: mediaURL) ?? 0, 42.5, accuracy: 0.01)
        let entry = try XCTUnwrap(store2.entry(for: mediaURL))
        XCTAssertEqual(entry.audioTrackID, 2)
        XCTAssertEqual(entry.subtitleTrackID, 3)
        XCTAssertEqual(entry.scalingModeRaw, VideoScalingMode.lanczos3.rawValue)
        XCTAssertEqual(entry.displayTitle, "sample_movie")
        XCTAssertTrue(entry.hasResumePosition)
        XCTAssertEqual(entry.progressFraction, 42.5 / 120.0, accuracy: 0.001)

        // Existing files only returns secondMediaURL newest-first, filtering out missingURL.
        let existingRecents = store2.recentEntries(limit: 10, onlyExistingFiles: true)
        XCTAssertEqual(existingRecents.map(\.displayTitle), ["second_clip", "sample_movie"])
        XCTAssertEqual(store2.recentEntries(limit: 10, onlyExistingFiles: false).count, 3)

        // Removing an entry persists across reloads.
        store2.removeEntry(for: secondMediaURL)
        let store3 = PlaybackHistoryStore(storeURL: storeURL)
        XCTAssertEqual(store3.recentEntries(limit: 10, onlyExistingFiles: true).map(\.displayTitle), ["sample_movie"])

        // Near EOF (>= 96%) clears resume position so completed files start fresh.
        store3.saveProgress(for: mediaURL, position: 118.0, duration: 120.0)
        XCTAssertNil(store3.resumePosition(for: mediaURL))
        XCTAssertFalse(try XCTUnwrap(store3.entry(for: mediaURL)).hasResumePosition)

        store3.clearAll()
        XCTAssertTrue(store3.recentEntries(limit: 10, onlyExistingFiles: false).isEmpty)
    }

    func testPlaylistManagerFolderDiscoveryAndNavigation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_playlist_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ep1 = dir.appendingPathComponent("Ep01.mkv")
        let ep2 = dir.appendingPathComponent("Ep02.mkv")
        let ep10 = dir.appendingPathComponent("Ep10.mkv")
        let notes = dir.appendingPathComponent("notes.txt")
        for f in [ep10, ep1, ep2, notes] {
            FileManager.default.createFile(atPath: f.path, contents: Data())
        }

        let manager = PlaylistManager()
        manager.loadFromSingleURL(ep2)
        XCTAssertEqual(manager.items.map(\.title), ["Ep01", "Ep02", "Ep10"])
        XCTAssertEqual(manager.currentIndex, 1)
        XCTAssertTrue(manager.hasNext)
        XCTAssertTrue(manager.hasPrevious)

        XCTAssertEqual(manager.advanceToNext()?.title, "Ep10")
        XCTAssertFalse(manager.hasNext)
        XCTAssertEqual(manager.advanceToPrevious()?.title, "Ep02")
    }

    func testABLoopBackwardStepAndScreenshotCapture() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_phase3_\(UUID().uuidString).mp4")
        let shotDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_shots_\(UUID().uuidString)", isDirectory: true)
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_hist_p3_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: shotDir)
            try? FileManager.default.removeItem(at: storeURL)
        }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=2",
            "-c:v", "h264_videotoolbox", "-b:v", "800k",
            tempURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        session.open(url: tempURL, autoPlay: false, restoreHistory: false)
        XCTAssertEqual(session.state, .paused)

        // Ensure a frame is decoded and presented
        session.stepForwardFrame()
        session.stepForwardFrame()
        let shotURL = try XCTUnwrap(session.captureScreenshot(to: shotDir))
        let pngData = try Data(contentsOf: shotURL)
        XCTAssertGreaterThan(pngData.count, 100)
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

        session.stepBackwardFrame()
        Thread.sleep(forTimeInterval: 0.15)

        session.toggleABLoop()
        XCTAssertNotNil(session.loopStart)
        XCTAssertNil(session.loopEnd)
        session.seek(to: 1.2)
        Thread.sleep(forTimeInterval: 0.1)
        session.toggleABLoop()
        XCTAssertNotNil(session.loopEnd)
        session.clearABLoop()
        XCTAssertNil(session.loopStart)
        XCTAssertNil(session.loopEnd)

        session.close()
    }

    func testOnDeviceAudioExtractionTranscriptionAndTranslation() async throws {
        guard #available(macOS 26.0, *) else {
            throw XCTSkip("Requires macOS 26.0+ SpeechAnalyzer")
        }
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        let sayPath = "/usr/bin/say"
        try XCTSkipUnless(
            FileManager.default.isExecutableFile(atPath: ffmpegPath) &&
            FileManager.default.isExecutableFile(atPath: sayPath),
            "ffmpeg or say CLI unavailable"
        )

        let spokenM4A = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_say_\(UUID().uuidString).m4a")
        let muxedMKV = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_speech_test_\(UUID().uuidString).mkv")
        let expectedSRT = muxedMKV.deletingPathExtension().appendingPathExtension("es.srt")
        defer {
            try? FileManager.default.removeItem(at: spokenM4A)
            try? FileManager.default.removeItem(at: muxedMKV)
            try? FileManager.default.removeItem(at: expectedSRT)
        }

        let sayProc = Process()
        sayProc.executableURL = URL(fileURLWithPath: sayPath)
        sayProc.arguments = ["-o", spokenM4A.path, "--data-format=aac", "Welcome to Luma media player on Apple Silicon."]
        try sayProc.run()
        sayProc.waitUntilExit()
        XCTAssertEqual(sayProc.terminationStatus, 0)

        let muxProc = Process()
        muxProc.executableURL = URL(fileURLWithPath: ffmpegPath)
        muxProc.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "color=c=black:s=320x180:r=24:d=5",
            "-i", spokenM4A.path,
            "-c:v", "libx264", "-c:a", "copy", "-shortest",
            muxedMKV.path
        ]
        try muxProc.run()
        muxProc.waitUntilExit()
        XCTAssertEqual(muxProc.terminationStatus, 0)

        let extractedURL = try AudioTrackExtractor.extractMono16kAudio(from: muxedMKV)
        defer { try? FileManager.default.removeItem(at: extractedURL) }

        let cues = try await SubtitleAIService.transcribeAudioFile(at: extractedURL, localeIdentifier: "en-US")
        XCTAssertFalse(cues.isEmpty)
        let combined = cues.map(\.text).joined(separator: " ").lowercased()
        XCTAssertTrue(combined.contains("welcome") || combined.contains("silicon") || combined.contains("media"))

        let translated = try await SubtitleAIService.translateCues(cues, from: "en", to: "es")
        XCTAssertEqual(translated.count, cues.count)
        XCTAssertFalse(translated[0].text.isEmpty)

        let savedURL = SubtitleAIService.saveSRT(cues: translated, nextTo: muxedMKV, languageCode: "es")
        XCTAssertEqual(savedURL, expectedSRT)
        let reparsed = try SubtitleParser.parse(content: String(contentsOf: expectedSRT, encoding: .utf8))
        XCTAssertEqual(reparsed.count, translated.count)

        // Also verify real-time streaming PCM pipeline emits progressive volatile and finalized events
        // directly from an offset timestamp without pre-extracting an intermediate audio file.
        var sawVolatile = false
        var finalizedStreamCues: [SubtitleCue] = []
        let liveStream = SubtitleAIService.liveSubtitleStream(
            from: muxedMKV,
            startSeconds: 0.0,
            localeIdentifier: "en-US"
        )
        for try await event in liveStream {
            switch event {
            case .volatile(let v):
                if !v.text.isEmpty { sawVolatile = true }
            case .finalized(let items):
                finalizedStreamCues.append(contentsOf: items)
            }
        }
        XCTAssertTrue(sawVolatile, "Expected progressive volatile real-time subtitle updates")
        XCTAssertFalse(finalizedStreamCues.isEmpty)
    }

    func testAspectRatioScaleCalculationsAndHistoryPersistence() throws {
        // 16:9 video in 16:10 drawable
        let origScale = MetalVideoRenderer.computeVideoScale(
            videoWidth: 1920,
            videoHeight: 1080,
            drawableWidth: 1600,
            drawableHeight: 1000,
            aspectRatioMode: .original
        )
        XCTAssertEqual(origScale.x, 1.0, accuracy: 0.001)
        XCTAssertEqual(origScale.y, Float(1.6 / (16.0 / 9.0)), accuracy: 0.001)

        // Fill mode zooms horizontally to eliminate letterboxing while preserving proportions
        let fillScale = MetalVideoRenderer.computeVideoScale(
            videoWidth: 1920,
            videoHeight: 1080,
            drawableWidth: 1600,
            drawableHeight: 1000,
            aspectRatioMode: .fill
        )
        XCTAssertEqual(fillScale.y, 1.0, accuracy: 0.001)
        XCTAssertEqual(fillScale.x, Float((16.0 / 9.0) / 1.6), accuracy: 0.001)

        // Forced 4:3 pillarboxes inside 16:10 drawable
        let fourThreeScale = MetalVideoRenderer.computeVideoScale(
            videoWidth: 1920,
            videoHeight: 1080,
            drawableWidth: 1600,
            drawableHeight: 1000,
            aspectRatioMode: .ratio4x3
        )
        XCTAssertEqual(fourThreeScale.y, 1.0, accuracy: 0.001)
        XCTAssertEqual(fourThreeScale.x, Float((4.0 / 3.0) / 1.6), accuracy: 0.001)

        // Stretch fills exact drawable bounds
        let stretchScale = MetalVideoRenderer.computeVideoScale(
            videoWidth: 1920,
            videoHeight: 1080,
            drawableWidth: 1600,
            drawableHeight: 1000,
            aspectRatioMode: .stretch
        )
        XCTAssertEqual(stretchScale.x, 1.0, accuracy: 0.001)
        XCTAssertEqual(stretchScale.y, 1.0, accuracy: 0.001)

        // Aspect ratio preference round-trips via PlaybackHistoryStore
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_aspect_hist_\(UUID().uuidString).json")
        let mediaURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aspect_sample_\(UUID().uuidString).mp4")
        defer {
            try? FileManager.default.removeItem(at: storeURL)
            try? FileManager.default.removeItem(at: mediaURL)
        }
        let store = PlaybackHistoryStore(storeURL: storeURL)
        store.saveProgress(for: mediaURL, position: 10, duration: 100, aspectRatio: .ratio21x9)
        let reloaded = PlaybackHistoryStore(storeURL: storeURL)
        XCTAssertEqual(reloaded.entry(for: mediaURL)?.aspectRatioRaw, VideoAspectRatioMode.ratio21x9.rawValue)
    }

    func testVolumeCurveAndPersistence() throws {
        XCTAssertEqual(AudioEngine.mixerGain(for: 0.0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(AudioEngine.mixerGain(for: 0.5), 0.25, accuracy: 0.0001)
        XCTAssertEqual(AudioEngine.mixerGain(for: 1.0), 1.0, accuracy: 0.0001)

        let defaults = UserDefaults.standard
        let oldVolume = defaults.object(forKey: "luma.volume")
        let oldMuted = defaults.object(forKey: "luma.isMuted")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_vol_hist_\(UUID().uuidString).json")
        defer {
            if let oldVolume { defaults.set(oldVolume, forKey: "luma.volume") } else { defaults.removeObject(forKey: "luma.volume") }
            if let oldMuted { defaults.set(oldMuted, forKey: "luma.isMuted") } else { defaults.removeObject(forKey: "luma.isMuted") }
            try? FileManager.default.removeItem(at: storeURL)
        }

        defaults.removeObject(forKey: "luma.volume")
        defaults.removeObject(forKey: "luma.isMuted")

        // First launch uses comfortable default (0.65) instead of max 1.0
        let s1 = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        XCTAssertEqual(s1.volume, 0.65, accuracy: 0.001)
        XCTAssertFalse(s1.isMuted)

        s1.setVolume(0.35)
        s1.toggleMute()
        s1.close()

        // Subsequent session restores saved volume and mute preference
        let s2 = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        XCTAssertEqual(s2.volume, 0.35, accuracy: 0.001)
        XCTAssertTrue(s2.isMuted)
        s2.close()
    }

    func testRapidSeekCoalescingBFramePreRollAndLazyThumbnail() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_seek_opt_\(UUID().uuidString).mp4")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_seek_hist_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: storeURL)
        }

        // 6-second multi-GOP H.264 stream with B-frames + AAC audio so backward seek triggers B-frame pre-roll.
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=640x360:rate=24:duration=6",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=6",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "48", "-bf", "3",
            "-c:a", "aac", "-b:a", "96k",
            tempURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        defer { session.close() }

        final class StateBox: @unchecked Sendable {
            let lock = NSLock()
            var deliveredPTS: TimeInterval?
            var fulfilled = false
        }

        let box = StateBox()
        let postSeekExp = expectation(description: "Post-seek frame delivered")
        session.onFrameNeedsImmediateDisplay = { frame in
            box.lock.lock()
            box.deliveredPTS = frame.pts
            if !box.fulfilled, frame.pts >= 3.55 && frame.pts <= 3.95 {
                box.fulfilled = true
                postSeekExp.fulfill()
            }
            box.lock.unlock()
        }

        session.open(url: tempURL, autoPlay: false, restoreHistory: false)
        XCTAssertEqual(session.state, .paused)

        // Rapid burst of jumps simulating arrow-key mashing / quick scrub clicks.
        let startDispatch = CFAbsoluteTimeGetCurrent()
        for target in [1.4, 2.7, 4.9, 3.75] {
            session.seek(to: target)
        }
        let dispatchElapsed = CFAbsoluteTimeGetCurrent() - startDispatch
        XCTAssertLessThan(dispatchElapsed, 0.25, "Rapid seek dispatch must not block waiting on FFmpeg I/O")

        wait(for: [postSeekExp], timeout: 3.0)
        box.lock.lock()
        let finalPTS = box.deliveredPTS
        box.lock.unlock()
        XCTAssertNotNil(finalPTS)
        XCTAssertEqual(finalPTS ?? -1, 3.75, accuracy: 0.25)

        // Lazy thumbnail generator still opens on demand when hovering scrub bar.
        let thumbExp = expectation(description: "Lazy hover thumbnail arrives")
        session.requestHoverThumbnail(at: 2.5) { _, image in
            if image != nil {
                thumbExp.fulfill()
            }
        }
        wait(for: [thumbExp], timeout: 2.0)
    }

    func testResumeSeekSkipsZeroAndAsyncHistoryFlushes() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_resume_opt_\(UUID().uuidString).mp4")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_resume_hist_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: tempURL)
            try? FileManager.default.removeItem(at: storeURL)
        }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=5",
            "-c:v", "h264_videotoolbox", "-b:v", "600k",
            tempURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let store = PlaybackHistoryStore(storeURL: storeURL)
        store.saveProgress(for: tempURL, position: 3.2, duration: 5.0, flushImmediately: false)

        let session = MediaSession(historyStore: store)
        final class ResumeStateBox: @unchecked Sendable {
            let lock = NSLock()
            var firstPTS: TimeInterval?
        }

        let box = ResumeStateBox()
        let firstFrameExp = expectation(description: "First resumed frame arrives near resume timestamp")
        session.onFrameNeedsImmediateDisplay = { frame in
            box.lock.lock()
            if box.firstPTS == nil {
                box.firstPTS = frame.pts
                firstFrameExp.fulfill()
            }
            box.lock.unlock()
        }

        session.open(url: tempURL, autoPlay: false, restoreHistory: true)
        XCTAssertEqual(session.currentTime, 3.2, accuracy: 0.05)

        wait(for: [firstFrameExp], timeout: 2.0)
        box.lock.lock()
        let decodedFirst = box.firstPTS ?? -1
        box.lock.unlock()
        XCTAssertGreaterThanOrEqual(decodedFirst, 3.0, "Resume open should pre-seek directly instead of decoding from 0.0s")

        session.setAspectRatioMode(.ratio16x9)
        session.close()
        session.flushHistory()

        let reloaded = PlaybackHistoryStore(storeURL: storeURL)
        XCTAssertEqual(reloaded.entry(for: tempURL)?.aspectRatioRaw, VideoAspectRatioMode.ratio16x9.rawValue)
    }
}
