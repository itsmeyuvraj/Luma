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
            ring.write(samples: $0.baseAddress!, frameCount: 12, chunkStartPTS: 0.0, epoch: 0)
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
            ring.write(samples: $0.baseAddress!, frameCount: 10, chunkStartPTS: 1.0, epoch: 0)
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
                    ring.write(samples: $0.baseAddress!, frameCount: n, chunkStartPTS: Double(produced) / 48_000.0, epoch: 0)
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

        // Verify UTF-8 BOM + Windows-1252/Latin-1 fallback loading (TC-EC-020).
        let subTempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_sub_enc_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: subTempDir) }
        try? FileManager.default.createDirectory(at: subTempDir, withIntermediateDirectories: true)

        let bomURL = subTempDir.appendingPathComponent("bom_crlf.srt")
        let bomData = Data("\u{FEFF}1\r\n00:00:01,000 --> 00:00:03,000\r\nFirst BOM Cue\r\n".utf8)
        XCTAssertNoThrow(try bomData.write(to: bomURL))
        let engine = SubtitleEngine(packetQueue: PacketQueue(maxBytes: 1024))
        XCTAssertNoThrow(try engine.loadExternalFile(at: bomURL))
        XCTAssertEqual(engine.currentTextCues().map(\.text), ["First BOM Cue"])

        let latinURL = subTempDir.appendingPathComponent("latin1.srt")
        if let latinData = "1\n00:00:01,000 --> 00:00:03,000\nCafé noir\n".data(using: .windowsCP1252) {
            XCTAssertNoThrow(try latinData.write(to: latinURL))
            XCTAssertNoThrow(try engine.loadExternalFile(at: latinURL))
            XCTAssertEqual(engine.currentTextCues().map(\.text), ["Café noir"])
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
        let shotURL2 = try XCTUnwrap(session.captureScreenshot(to: shotDir))
        XCTAssertNotEqual(shotURL, shotURL2, "Rapid back-to-back screenshots within the same second must not overwrite")
        let pngData = try Data(contentsOf: shotURL)
        let pngData2 = try Data(contentsOf: shotURL2)
        XCTAssertGreaterThan(pngData.count, 100)
        XCTAssertEqual(Array(pngData.prefix(4)), [0x89, 0x50, 0x4E, 0x47])
        XCTAssertEqual(Array(pngData2.prefix(4)), [0x89, 0x50, 0x4E, 0x47])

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

    func testAudioRingBufferEpochFlushClockAndSilence() {
        // 1. Deterministic single-writer flush / silence / epoch-gating checks
        let ring = SPSCAudioRingBuffer(capacityFrames: 64, channels: 2, sampleRate: 48_000)
        var preSeekSamples = [Float](repeating: 0.75, count: 32 * 2)
        let wrotePre = preSeekSamples.withUnsafeMutableBufferPointer {
            ring.write(samples: $0.baseAddress!, frameCount: 32, chunkStartPTS: 1.0, epoch: 1)
        }
        XCTAssertEqual(wrotePre, 32)
        XCTAssertEqual(ring.currentMediaPTS(expectedEpoch: 1) ?? -1, 1.0, accuracy: 0.001)

        // Seek coordinator requests epoch 2 without resetting readIndexPtr from another thread.
        ring.requestFlush(epoch: 2)
        XCTAssertNil(ring.currentMediaPTS(expectedEpoch: 1))
        XCTAssertNil(ring.currentMediaPTS(expectedEpoch: 2))
        XCTAssertEqual(ring.availableToReadFrames, 0)

        // Pre-seek write attempts with stale epoch must be rejected cleanly.
        let staleWrite = preSeekSamples.withUnsafeMutableBufferPointer {
            ring.write(samples: $0.baseAddress!, frameCount: 8, chunkStartPTS: 2.0, epoch: 1)
        }
        XCTAssertEqual(staleWrite, 0)

        // Consumer outputs clean silence without consuming pre-seek frames while flush is pending.
        var leftSil = [Float](repeating: 9.0, count: 16)
        var rightSil = [Float](repeating: 9.0, count: 16)
        let consumedDuringFlush = leftSil.withUnsafeMutableBufferPointer { lBuf in
            rightSil.withUnsafeMutableBufferPointer { rBuf in
                ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 16)
            }
        }
        XCTAssertEqual(consumedDuringFlush, 0)
        XCTAssertTrue(leftSil.allSatisfy { $0 == 0.0 })
        XCTAssertTrue(rightSil.allSatisfy { $0 == 0.0 })

        var interleavedSil = [Float](repeating: 9.0, count: 16 * 2)
        let consumedInterleaved = interleavedSil.withUnsafeMutableBufferPointer {
            ring.readInterleaved(into: $0.baseAddress!, frameCount: 16)
        }
        XCTAssertEqual(consumedInterleaved, 0)
        XCTAssertTrue(interleavedSil.allSatisfy { $0 == 0.0 })

        // Producer applies flush at epoch 2 -> snapshot epoch is still guarded for callers expecting != 2.
        ring.applyFlush(targetPTS: 42.0, epoch: 2)
        XCTAssertNil(ring.currentMediaPTS(expectedEpoch: 1))
        XCTAssertEqual(ring.currentMediaPTS(expectedEpoch: 2) ?? -1, 42.0, accuracy: 0.001)

        var postSeekSamples = [Float](repeating: -0.5, count: 16 * 2)
        let wrotePost = postSeekSamples.withUnsafeMutableBufferPointer {
            ring.write(samples: $0.baseAddress!, frameCount: 16, chunkStartPTS: 42.0, epoch: 2)
        }
        XCTAssertEqual(wrotePost, 16)
        XCTAssertEqual(ring.availableToReadFrames, 16)
        XCTAssertEqual(ring.currentMediaPTS(expectedEpoch: 2) ?? -1, 42.0, accuracy: 0.001)

        var outLeft = [Float](repeating: 0, count: 8)
        var outRight = [Float](repeating: 0, count: 8)
        let readPost = outLeft.withUnsafeMutableBufferPointer { lBuf in
            outRight.withUnsafeMutableBufferPointer { rBuf in
                ring.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 8)
            }
        }
        XCTAssertEqual(readPost, 8)
        XCTAssertTrue(outLeft.allSatisfy { $0 == -0.5 })
        XCTAssertTrue(outRight.allSatisfy { $0 == -0.5 })
        XCTAssertEqual(ring.currentMediaPTS(expectedEpoch: 2) ?? -1, 42.0 + 8.0 / 48_000.0, accuracy: 0.0001)

        // 2. Concurrent producer + consumer + seek-coordinator stress (zero seqlock deadlock, monotonic epoch PTS)
        let stressRing = SPSCAudioRingBuffer(capacityFrames: 4096, channels: 2, sampleRate: 48_000)
        final class EpochState: @unchecked Sendable {
            let lock = NSLock()
            var requestedEpoch: UInt64 = 1
            var stop = false
        }
        let shared = EpochState()

        let producerExp = expectation(description: "stress producer")
        let consumerExp = expectation(description: "stress consumer")
        let coordinatorExp = expectation(description: "stress coordinator")

        DispatchQueue.global(qos: .userInitiated).async {
            var appliedEpoch: UInt64 = 0
            var frameInEpoch = 0
            var buf = [Float](repeating: 0, count: 256 * 2)
            while true {
                shared.lock.lock()
                let reqEpoch = shared.requestedEpoch
                let done = shared.stop
                shared.lock.unlock()
                if done { break }

                if appliedEpoch != reqEpoch {
                    appliedEpoch = reqEpoch
                    frameInEpoch = 0
                    stressRing.applyFlush(targetPTS: Double(reqEpoch) * 100.0, epoch: reqEpoch)
                }

                let marker = Float(appliedEpoch)
                for i in 0..<256 {
                    buf[i * 2] = marker
                    buf[i * 2 + 1] = marker
                }
                let startPTS = Double(appliedEpoch) * 100.0 + Double(frameInEpoch) / 48_000.0
                let wrote = buf.withUnsafeBufferPointer {
                    stressRing.write(samples: $0.baseAddress!, frameCount: 256, chunkStartPTS: startPTS, epoch: appliedEpoch)
                }
                frameInEpoch += wrote
                if wrote == 0 {
                    Thread.sleep(forTimeInterval: 0.0003)
                }
            }
            producerExp.fulfill()
        }

        DispatchQueue.global(qos: .userInteractive).async {
            var lastEpochSeen: Float = 0
            var left = [Float](repeating: 0, count: 128)
            var right = [Float](repeating: 0, count: 128)
            while true {
                shared.lock.lock()
                let done = shared.stop
                let curReq = shared.requestedEpoch
                shared.lock.unlock()

                let read = left.withUnsafeMutableBufferPointer { lBuf in
                    right.withUnsafeMutableBufferPointer { rBuf in
                        stressRing.readDeinterleavedStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: 128)
                    }
                }
                if read > 0 {
                    for i in 0..<read {
                        XCTAssertEqual(left[i], right[i])
                        XCTAssertGreaterThanOrEqual(left[i], lastEpochSeen)
                        lastEpochSeen = left[i]
                    }
                } else {
                    for i in 0..<128 {
                        XCTAssertEqual(left[i], 0.0)
                        XCTAssertEqual(right[i], 0.0)
                    }
                }

                if let pts = stressRing.currentMediaPTS(expectedEpoch: curReq) {
                    XCTAssertGreaterThanOrEqual(pts, Double(curReq) * 100.0 - 0.001)
                }

                if done { break }
                Thread.sleep(forTimeInterval: 0.0002)
            }
            consumerExp.fulfill()
        }

        DispatchQueue.global(qos: .utility).async {
            for e in UInt64(2)...UInt64(25) {
                Thread.sleep(forTimeInterval: 0.008)
                shared.lock.lock()
                shared.requestedEpoch = e
                stressRing.requestFlush(epoch: e)
                shared.lock.unlock()
            }
            Thread.sleep(forTimeInterval: 0.03)
            shared.lock.lock()
            shared.stop = true
            shared.lock.unlock()
            coordinatorExp.fulfill()
        }

        wait(for: [coordinatorExp, producerExp, consumerExp], timeout: 10.0)
    }

    func testSubtitleOffMidPlaybackAndSavedTracksReopenNoFreeze() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let mkvURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_sub_off_\(UUID().uuidString).mkv")
        let srtURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_sub_off_\(UUID().uuidString).srt")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_sub_off_hist_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: mkvURL)
            try? FileManager.default.removeItem(at: srtURL)
            try? FileManager.default.removeItem(at: storeURL)
        }

        let srtText = """
        1
        00:00:00,000 --> 00:00:03,500
        Embedded subtitle line 1
        """
        try srtText.write(to: srtURL, atomically: true, encoding: .utf8)

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=4",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=4",
            "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=4",
            "-i", srtURL.path,
            "-map", "0:v:0",
            "-map", "1:a:0",
            "-map", "2:a:0",
            "-map", "3:s:0",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-c:a", "aac", "-b:a", "64k",
            "-c:s", "srt",
            "-disposition:s:0", "default",
            mkvURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0, "ffmpeg failed to create multi-track MKV")

        // A. Turn embedded subtitles off mid-playback and ensure video/audio do not freeze
        let session1 = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        session1.open(url: mkvURL, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(session1.state, .playing)
        let meta = try XCTUnwrap(session1.metadata)
        XCTAssertEqual(meta.audioTracks.count, 2)
        XCTAssertEqual(meta.subtitleTracks.count, 1)
        XCTAssertGreaterThanOrEqual(session1.selectedSubtitleTrackID, 0)

        let secondAudioID = meta.audioTracks[1].id

        // Pump presentation until first frame arrives
        let baseHost = CACurrentMediaTime()
        var firstPTS: TimeInterval?
        for i in 0..<25 {
            if let f = session1.frameForPresentation(atHostTime: baseHost + Double(i) * 0.03) {
                firstPTS = f.pts
                break
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let initialFramePTS = try XCTUnwrap(firstPTS)

        // Disable embedded subtitles mid-playback
        session1.selectSubtitleTrack(id: -1)
        XCTAssertEqual(session1.selectedSubtitleTrackID, -1)

        Thread.sleep(forTimeInterval: 0.25)
        let postDisableHost = CACurrentMediaTime()
        var laterPTS = initialFramePTS
        for i in 0..<25 {
            if let f = session1.frameForPresentation(atHostTime: postDisableHost + Double(i) * 0.04) {
                laterPTS = max(laterPTS, f.pts)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(laterPTS, initialFramePTS + 0.05, "Video must keep advancing after turning subtitles off")
        session1.close()

        // B. Reopen with saved subtitleTrackID = -1 and non-default audioTrackID at resumePTS = 0
        let historyStore = PlaybackHistoryStore(storeURL: storeURL)
        historyStore.saveProgress(
            for: mkvURL,
            position: 0.0,
            duration: meta.duration,
            audioTrackID: secondAudioID,
            subtitleTrackID: -1,
            flushImmediately: true
        )

        let session2 = MediaSession(historyStore: historyStore)
        session2.open(url: mkvURL, autoPlay: true, restoreHistory: true)
        XCTAssertEqual(session2.state, .playing)
        XCTAssertEqual(session2.selectedAudioTrackID, secondAudioID)
        XCTAssertEqual(session2.selectedSubtitleTrackID, -1)

        Thread.sleep(forTimeInterval: 0.30)
        let reopenHost = CACurrentMediaTime()
        var maxReopenPTS: TimeInterval = 0
        for i in 0..<25 {
            if let f = session2.frameForPresentation(atHostTime: reopenHost + Double(i) * 0.04) {
                maxReopenPTS = max(maxReopenPTS, f.pts)
            }
            Thread.sleep(forTimeInterval: 0.02)
        }
        XCTAssertGreaterThan(maxReopenPTS, 0.1, "Video must continue streaming cleanly when reopening with saved audio track and subtitles off")
        session2.close()
    }

    func testLetterboxTextSubtitleRendersInBottomLetterboxBar() throws {
        let renderer = try XCTUnwrap(MetalVideoRenderer())

        // Wide 21:9 (2560x1080) green frame rendered into a 16:9 (1920x1080) drawable
        let videoWidth = 2560
        let videoHeight = 1080
        var pbOut: CVPixelBuffer?
        let pbAttrs: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            videoWidth,
            videoHeight,
            kCVPixelFormatType_32BGRA,
            pbAttrs as CFDictionary,
            &pbOut
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOut)

        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            for y in 0..<videoHeight {
                let row = base.advanced(by: y * bpr)
                for x in 0..<videoWidth {
                    row[x * 4 + 0] = 0    // B
                    row[x * 4 + 1] = 200  // G
                    row[x * 4 + 2] = 0    // R
                    row[x * 4 + 3] = 255  // A
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let frame = DecodedVideoFrame(
            storage: .pixelBuffer(PixelBufferBox(pb)),
            pts: 0,
            duration: 1.0 / 24.0,
            epoch: 1,
            width: videoWidth,
            height: videoHeight,
            isHardware: true,
            bitDepth: 8,
            colorInfo: .defaultSDR
        )

        let drawW = 1920
        let drawH = 1080
        let cue = SubtitleCue(startTime: 0, endTime: 5, text: "Bottom Letterbox Line 1\nBottom Letterbox Line 2")
        let tex = try XCTUnwrap(
            renderer.renderOffscreen(
                frame: frame,
                subtitleCue: cue,
                targetSize: CGSize(width: drawW, height: drawH),
                edrHeadroom: 1.0,
                scalingMode: .bilinear,
                aspectRatioMode: .original
            )
        )

        var pixels = [Float16](repeating: 0, count: drawW * drawH * 4)
        pixels.withUnsafeMutableBytes { raw in
            tex.getBytes(
                raw.baseAddress!,
                bytesPerRow: drawW * 4 * MemoryLayout<Float16>.stride,
                from: MTLRegionMake2D(0, 0, drawW, drawH),
                mipmapLevel: 0
            )
        }

        // Video scale Y is 0.75 -> video occupies rows 135..<945; bottom letterbox bar is rows 945..<1080.
        var nonBlackPixelsInBottomBar = 0
        for y in 950..<1075 {
            for x in 400..<1520 {
                let idx = (y * drawW + x) * 4
                let r = Float(pixels[idx + 0])
                let g = Float(pixels[idx + 1])
                let b = Float(pixels[idx + 2])
                if r > 0.1 || g > 0.1 || b > 0.1 {
                    nonBlackPixelsInBottomBar += 1
                }
            }
        }
        XCTAssertGreaterThan(nonBlackPixelsInBottomBar, 100, "Expected rendered subtitle pixels inside bottom letterbox bar")

        // Verify top letterbox bar stays black
        let topBarIdx = (40 * drawW + (drawW / 2)) * 4
        XCTAssertLessThan(Float(pixels[topBarIdx + 1]), 0.01)
    }

    func testHDR10PQReferenceWhiteAndHLGSanity() throws {
        let renderer = try XCTUnwrap(MetalVideoRenderer())

        func make10BitNeutralFrame(ySample16: UInt16, colorInfo: VideoColorInfo) throws -> DecodedVideoFrame {
            let width = 64
            let height = 64
            var pbOut: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
                &pbOut
            )
            XCTAssertEqual(status, kCVReturnSuccess)
            let pb = try XCTUnwrap(pbOut)

            CVPixelBufferLockBaseAddress(pb, [])
            if let yRaw = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
                let yPtr = yRaw.assumingMemoryBound(to: UInt16.self)
                let yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0) / MemoryLayout<UInt16>.stride
                for y in 0..<height {
                    for x in 0..<width {
                        yPtr[y * yStride + x] = ySample16
                    }
                }
            }
            if let uvRaw = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
                let uvPtr = uvRaw.assumingMemoryBound(to: UInt16.self)
                let uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1) / MemoryLayout<UInt16>.stride
                let uvHeight = CVPixelBufferGetHeightOfPlane(pb, 1)
                let uvWidth = CVPixelBufferGetWidthOfPlane(pb, 1)
                for y in 0..<uvHeight {
                    for x in 0..<uvWidth {
                        uvPtr[y * uvStride + x * 2 + 0] = 0x8000
                        uvPtr[y * uvStride + x * 2 + 1] = 0x8000
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            return DecodedVideoFrame(
                storage: .pixelBuffer(PixelBufferBox(pb)),
                pts: 0,
                duration: 1.0 / 24.0,
                epoch: 1,
                width: width,
                height: height,
                isHardware: true,
                bitDepth: 10,
                colorInfo: colorInfo
            )
        }

        func readCenterRGB(_ tex: MTLTexture) -> (Float, Float, Float) {
            var pixels = [Float16](repeating: 0, count: tex.width * tex.height * 4)
            pixels.withUnsafeMutableBytes { raw in
                tex.getBytes(
                    raw.baseAddress!,
                    bytesPerRow: tex.width * 4 * MemoryLayout<Float16>.stride,
                    from: MTLRegionMake2D(0, 0, tex.width, tex.height),
                    mipmapLevel: 0
                )
            }
            let idx = ((tex.height / 2) * tex.width + (tex.width / 2)) * 4
            return (Float(pixels[idx]), Float(pixels[idx + 1]), Float(pixels[idx + 2]))
        }

        // 1. 203-nit PQ (PQ = 0.58069 -> 16-bit normalized ~ 38055) at EDR headroom 2.0 maps near 1.0 linear SDR white.
        let pqInfo = VideoColorInfo(
            range: .full,
            matrix: .bt2020,
            transfer: .pq,
            isWideGamutBT2020: true,
            masteringMaxLuminance: 1000.0,
            masteringMinLuminance: 0.005,
            maxCLL: 1000,
            maxFALL: 400
        )
        let pqFrame = try make10BitNeutralFrame(ySample16: 38_055, colorInfo: pqInfo)
        let pqTex = try XCTUnwrap(renderer.renderOffscreen(frame: pqFrame, edrHeadroom: 2.0))
        let pqRGB = readCenterRGB(pqTex)
        XCTAssertEqual(pqRGB.0, 1.0, accuracy: 0.03)
        XCTAssertEqual(pqRGB.1, 1.0, accuracy: 0.03)
        XCTAssertEqual(pqRGB.2, 1.0, accuracy: 0.03)

        // 2. HLG peak (0xFFFF full-range) at edrHeadroom 1.0 with high mastering metadata must NOT be double tone-mapped/crushed by BT.2390.
        let hlgInfo = VideoColorInfo(
            range: .full,
            matrix: .bt2020,
            transfer: .hlg,
            isWideGamutBT2020: true,
            masteringMaxLuminance: 4000.0,
            masteringMinLuminance: 0.005,
            maxCLL: 4000,
            maxFALL: 1000
        )
        let hlgPeakFrame = try make10BitNeutralFrame(ySample16: 0xFFFF, colorInfo: hlgInfo)
        let hlgTex = try XCTUnwrap(renderer.renderOffscreen(frame: hlgPeakFrame, edrHeadroom: 1.0))
        let hlgRGB = readCenterRGB(hlgTex)
        XCTAssertEqual(hlgRGB.1, 1.0, accuracy: 0.03, "HLG peak must reach display peak without BT.2390 crushing")
    }

    func testAudioOnlyPlaybackEndsAndTriggersCallback() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_audio_only_\(UUID().uuidString).wav")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_audio_only_hist_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: wavURL)
            try? FileManager.default.removeItem(at: storeURL)
        }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1",
            "-c:a", "pcm_s16le",
            wavURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        defer { session.close() }

        let endedExp = expectation(description: "Audio-only playback ended callback fired")
        session.onPlaybackEnded = {
            endedExp.fulfill()
        }

        session.open(url: wavURL, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(session.state, .playing)
        XCTAssertEqual(session.metadata?.videoTracks.count, 0)
        XCTAssertEqual(session.metadata?.audioTracks.count, 1)

        wait(for: [endedExp], timeout: 5.0)
        XCTAssertEqual(session.state, .ended)
    }

    func testOffMainThreadMediaSessionDeallocation() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_deinit_\(UUID().uuidString).wav")
        let storeURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_deinit_hist_\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: wavURL)
            try? FileManager.default.removeItem(at: storeURL)
        }

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=2",
            "-c:a", "pcm_s16le",
            wavURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        final class Holder: @unchecked Sendable {
            var session: MediaSession?
        }

        let holder = Holder()
        holder.session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        holder.session?.open(url: wavURL, autoPlay: true, restoreHistory: false)
        XCTAssertEqual(holder.session?.state, .playing)

        // Pump main runloop briefly so the UI timer is active, then drop last reference off the main thread.
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))

        let deinitExp = expectation(description: "Off-main-thread deinit completed cleanly")
        DispatchQueue.global(qos: .userInitiated).async {
            holder.session = nil
            deinitExp.fulfill()
        }

        wait(for: [deinitExp], timeout: 5.0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
    }

    func testDemuxerSelectStreamPreservesUnchangedStreamEpochs() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let mkvURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_demux_select_\(UUID().uuidString).mkv")
        let srtURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_demux_select_\(UUID().uuidString).srt")
        defer {
            try? FileManager.default.removeItem(at: mkvURL)
            try? FileManager.default.removeItem(at: srtURL)
        }

        try "1\n00:00:00,000 --> 00:00:04,000\nSample sub\n"
            .write(to: srtURL, atomically: true, encoding: .utf8)

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=5",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=5",
            "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=5",
            "-i", srtURL.path,
            "-map", "0:v:0",
            "-map", "1:a:0",
            "-map", "2:a:0",
            "-map", "3:s:0",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-c:a", "aac", "-b:a", "64k",
            "-c:s", "srt",
            mkvURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let demuxer = Demuxer(
            videoPacketQueue: PacketQueue(maxBytes: 64 * 1024),
            audioPacketQueue: PacketQueue(maxBytes: 32 * 1024),
            subtitlePacketQueue: PacketQueue(maxBytes: 16 * 1024)
        )
        let meta = try demuxer.open(url: mkvURL)
        XCTAssertEqual(meta.audioTracks.count, 2)
        XCTAssertEqual(meta.subtitleTracks.count, 1)

        let initialVideoEpoch = demuxer.videoPacketQueue.epoch
        let initialAudioEpoch = demuxer.audioPacketQueue.epoch
        let initialSubEpoch = demuxer.subtitlePacketQueue.epoch

        demuxer.startReading()
        defer { demuxer.close() }

        // Select second audio track and turn subtitles off while demuxLoop is running
        let newAudioEpoch = demuxer.selectStream(kind: .audio, streamIndex: meta.audioTracks[1].id)
        let newSubEpoch = demuxer.selectStream(kind: .subtitle, streamIndex: -1)

        XCTAssertGreaterThan(newAudioEpoch, initialAudioEpoch)
        XCTAssertGreaterThan(newSubEpoch, initialSubEpoch)
        XCTAssertEqual(demuxer.videoPacketQueue.epoch, initialVideoEpoch, "Changing audio/subtitle must not bump video epoch")

        // Drain a few video packets and confirm subsequent demuxed video packets still arrive with matching epoch
        var receivedMatchingVideoPackets = 0
        for _ in 0..<40 {
            switch demuxer.videoPacketQueue.pop() {
            case .packet(let pkt):
                XCTAssertEqual(pkt.epoch, initialVideoEpoch)
                receivedMatchingVideoPackets += 1
            case .eof, .aborted:
                break
            }
            if receivedMatchingVideoPackets >= 25 {
                break
            }
        }
        XCTAssertGreaterThanOrEqual(receivedMatchingVideoPackets, 25)
    }

    func testMediaMetadataDisplayName() {
        let localMeta = MediaMetadata(
            url: URL(fileURLWithPath: "/tmp/Big Buck Bunny.mkv"),
            title: "Encoded By Lavf",
            duration: 60,
            videoTracks: [],
            audioTracks: [],
            subtitleTracks: [],
            chapters: []
        )
        XCTAssertEqual(localMeta.displayName, "Big Buck Bunny.mkv")

        let streamWithTitle = MediaMetadata(
            url: URL(string: "https://example.com/live/stream.m3u8")!,
            title: "  Live Broadcast  ",
            duration: 0,
            videoTracks: [],
            audioTracks: [],
            subtitleTracks: [],
            chapters: []
        )
        XCTAssertEqual(streamWithTitle.displayName, "Live Broadcast")

        let streamWithoutTitle = MediaMetadata(
            url: URL(string: "https://example.com/media/clip.mp4")!,
            title: "   ",
            duration: 10,
            videoTracks: [],
            audioTracks: [],
            subtitleTracks: [],
            chapters: []
        )
        XCTAssertEqual(streamWithoutTitle.displayName, "clip.mp4")
    }

    func testStepForwardAfterSeekDoesNotRepeatFrame() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_step_seek_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let mp4URL = dir.appendingPathComponent("clip.mp4")
        let storeURL = dir.appendingPathComponent("history.json")
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=4",
            "-c:v", "libx264", "-preset", "ultrafast", "-g", "24", "-bf", "2",
            mp4URL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        defer { session.close() }

        final class DisplayedFrames: @unchecked Sendable {
            let lock = NSLock()
            var ptsList: [TimeInterval] = []
        }
        let displayed = DisplayedFrames()
        session.onFrameNeedsImmediateDisplay = { frame in
            displayed.lock.lock()
            displayed.ptsList.append(frame.pts)
            displayed.lock.unlock()
        }

        session.open(url: mp4URL, autoPlay: false, restoreHistory: false)
        XCTAssertEqual(session.state, .paused)

        displayed.lock.lock()
        displayed.ptsList.removeAll()
        displayed.lock.unlock()

        session.seek(to: 1.5)
        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            displayed.lock.lock()
            let gotSeek = !displayed.ptsList.isEmpty
            displayed.lock.unlock()
            if gotSeek { break }
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }

        displayed.lock.lock()
        let postSeekPTS = displayed.ptsList.last
        displayed.lock.unlock()
        let firstPTS = try XCTUnwrap(postSeekPTS, "Expected post-seek frame notification")

        session.stepForwardFrame()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        displayed.lock.lock()
        let afterFirstStepPTS = displayed.ptsList.last
        displayed.lock.unlock()
        let secondPTS = try XCTUnwrap(afterFirstStepPTS)
        XCTAssertGreaterThan(secondPTS, firstPTS + 0.01, "First stepForwardFrame() after seek repeated PTS \(firstPTS)")

        session.stepForwardFrame()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        displayed.lock.lock()
        let afterSecondStepPTS = displayed.ptsList.last
        displayed.lock.unlock()
        let thirdPTS = try XCTUnwrap(afterSecondStepPTS)
        XCTAssertGreaterThan(thirdPTS, secondPTS + 0.01, "Second stepForwardFrame() did not advance past \(secondPTS)")
    }

    func testSidecarSubtitleSkipsEmbeddedDecoderAndClearsTrackID() throws {
        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_sidecar_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let embeddedSRT = dir.appendingPathComponent("embedded.srt")
        try "1\n00:00:00,000 --> 00:00:03,000\nEmbedded Track Text\n"
            .write(to: embeddedSRT, atomically: true, encoding: .utf8)

        let mkvURL = dir.appendingPathComponent("movie.mkv")
        let sidecarSRT = dir.appendingPathComponent("movie.srt")
        let storeURL = dir.appendingPathComponent("history.json")

        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y", "-loglevel", "error",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=3",
            "-i", embeddedSRT.path,
            "-map", "0:v:0",
            "-map", "1:s:0",
            "-c:v", "libx264", "-preset", "ultrafast",
            "-c:s", "srt",
            mkvURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        try "1\n00:00:00,000 --> 00:00:03,000\nSidecar Subtitle Line\n"
            .write(to: sidecarSRT, atomically: true, encoding: .utf8)

        let session = MediaSession(historyStore: PlaybackHistoryStore(storeURL: storeURL))
        defer { session.close() }
        session.open(url: mkvURL, autoPlay: false, restoreHistory: false)

        XCTAssertEqual(session.metadata?.subtitleTracks.count, 1)
        XCTAssertEqual(session.externalSubtitleURL?.standardizedFileURL, sidecarSRT.standardizedFileURL)
        XCTAssertEqual(session.selectedSubtitleTrackID, -1)
        XCTAssertFalse(session.isEmbeddedSubtitleDecoderActive, "Embedded subtitle decoder must not run when sidecar loads")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.1))
        let cue = session.currentSubtitleCueForRender()
        XCTAssertEqual(cue?.text, "Sidecar Subtitle Line")
    }

    func testAudioEngineRateScaledLatencyAndSeekReset() {
        let ring = SPSCAudioRingBuffer(capacityFrames: 8192, channels: 2, sampleRate: 48_000)
        var samples = [Float](repeating: 0.1, count: 4800 * 2)
        let written = samples.withUnsafeBufferPointer { buf in
            ring.write(samples: buf.baseAddress!, frameCount: 4800, chunkStartPTS: 10.0, epoch: 1)
        }
        XCTAssertEqual(written, 4800)

        XCTAssertEqual(AudioEngine.mediaLatencySeconds(wallLatency: 0.05, rate: 2.0), 0.10, accuracy: 1e-6)
        XCTAssertEqual(AudioEngine.mediaLatencySeconds(wallLatency: 0.04, rate: 0.5), 0.02, accuracy: 1e-6)

        let audio = AudioEngine(ringBuffer: ring, sampleRate: 48_000)
        audio.setRate(1.0)
        let latencyAt1x = audio.outputLatencySeconds
        let pts1x = audio.currentAudioClockPTS(expectedEpoch: 1)
        XCTAssertEqual(pts1x ?? -1, max(0.0, 10.0 - latencyAt1x), accuracy: 1e-4)

        audio.setRate(2.0)
        XCTAssertEqual(audio.currentRate, 2.0, accuracy: 1e-6)
        let latencyAt2x = audio.outputLatencySeconds
        XCTAssertGreaterThanOrEqual(latencyAt2x, 0.0)
        let pts2x = audio.currentAudioClockPTS(expectedEpoch: 1)
        XCTAssertEqual(pts2x ?? -1, max(0.0, 10.0 - latencyAt2x * 2.0), accuracy: 1e-4)

        audio.resetForSeek()
        XCTAssertEqual(audio.currentRate, 2.0, accuracy: 1e-6)

        // Verify AUHAL device rebinding across real CoreAudio output devices without mutating global default output.
        let outputs = AudioEngine.availableOutputDevices()
        if outputs.count >= 2, let initialDefault = AudioEngine.systemDefaultOutputDeviceID(),
           let alternate = outputs.first(where: { $0.id != initialDefault && !$0.name.contains("CADefaultDeviceAggregate") }) {
            audio.setMuted(true)
            audio.start()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
            audio.setOutputDevice(alternate.id)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
            XCTAssertEqual(audio.activeOutputDeviceID, alternate.id)
            XCTAssertGreaterThan(audio.activeOutputSampleRate, 0)

            audio.setOutputDevice(nil)
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.25))
            XCTAssertEqual(audio.activeOutputDeviceID, initialDefault)
        }
        audio.stop()
    }

    func testMetalRendererScalingBypassAndUpscaleApplication() throws {
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .lanczos3, videoWidth: 1920, videoHeight: 1080,
                drawableWidth: 1920, drawableHeight: 1080, aspectRatioMode: .original
            ),
            .bilinear
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .lanczos3, videoWidth: 1920, videoHeight: 1080,
                drawableWidth: 1920, drawableHeight: 1200, aspectRatioMode: .original
            ),
            .bilinear
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .lanczos3, videoWidth: 3840, videoHeight: 1600,
                drawableWidth: 1920, drawableHeight: 1080, aspectRatioMode: .original
            ),
            .bilinear
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .lanczos3, videoWidth: 1920, videoHeight: 1080,
                drawableWidth: 1280, drawableHeight: 720, aspectRatioMode: .fill
            ),
            .bilinear
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .lanczos3, videoWidth: 1280, videoHeight: 720,
                drawableWidth: 2560, drawableHeight: 1440, aspectRatioMode: .original
            ),
            .lanczos3
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .bicubic, videoWidth: 1280, videoHeight: 720,
                drawableWidth: 1920, drawableHeight: 1080, aspectRatioMode: .stretch
            ),
            .bicubic
        )

        // End-to-end GPU check using a sharp 16x16 checkerboard pixel buffer.
        let srcW = 16
        let srcH = 16
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            srcW, srcH,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &pbOut
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOut)
        CVPixelBufferLockBaseAddress(pb, [])
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<srcH {
                for x in 0..<srcW {
                    let bright: UInt8 = ((x + y) & 1) == 0 ? 240 : 16
                    let off = y * bpr + x * 4
                    ptr[off] = bright
                    ptr[off + 1] = bright
                    ptr[off + 2] = bright
                    ptr[off + 3] = 255
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        let frame = DecodedVideoFrame(
            storage: .pixelBuffer(PixelBufferBox(pb)),
            pts: 0.0,
            duration: 1.0 / 24.0,
            epoch: 1,
            width: srcW,
            height: srcH,
            isHardware: true,
            bitDepth: 8,
            colorInfo: .defaultSDR
        )
        let renderer = try XCTUnwrap(MetalVideoRenderer())

        func readPixels(_ tex: MTLTexture) -> [Float16] {
            var px = [Float16](repeating: 0, count: tex.width * tex.height * 4)
            px.withUnsafeMutableBytes { raw in
                tex.getBytes(
                    raw.baseAddress!,
                    bytesPerRow: tex.width * 4 * MemoryLayout<Float16>.stride,
                    from: MTLRegionMake2D(0, 0, tex.width, tex.height),
                    mipmapLevel: 0
                )
            }
            return px
        }

        // 1:1 and downscaled must bypass Lanczos-3 identically to bilinear.
        for size in [CGSize(width: 16, height: 16), CGSize(width: 8, height: 8)] {
            let bilinearTex = try XCTUnwrap(renderer.renderOffscreen(frame: frame, targetSize: size, scalingMode: .bilinear))
            let lanczosTex = try XCTUnwrap(renderer.renderOffscreen(frame: frame, targetSize: size, scalingMode: .lanczos3))
            let bPx = readPixels(bilinearTex)
            let lPx = readPixels(lanczosTex)
            let maxDiff = zip(bPx, lPx).map { abs(Float($0) - Float($1)) }.max() ?? 0
            XCTAssertEqual(maxDiff, 0.0, accuracy: 1e-4, "Expected bypass at \(Int(size.width))x\(Int(size.height))")
        }

        // 4x upscale must apply Lanczos-3 visibly differently from bilinear.
        let upSize = CGSize(width: 64, height: 64)
        let upBilinear = try XCTUnwrap(renderer.renderOffscreen(frame: frame, targetSize: upSize, scalingMode: .bilinear))
        let upLanczos = try XCTUnwrap(renderer.renderOffscreen(frame: frame, targetSize: upSize, scalingMode: .lanczos3))
        let upDiff = zip(readPixels(upBilinear), readPixels(upLanczos)).map { abs(Float($0) - Float($1)) }.max() ?? 0
        XCTAssertGreaterThan(upDiff, 0.02, "Expected Lanczos-3 upscale output to differ meaningfully from bilinear")
    }

    func testCompanionMediaServerRangeAndCatalogStreaming() async throws {
        XCTAssertEqual(CompanionHTTPRangeParser.parse(headerValue: "bytes=0-99", fileSize: 1000), 0...99)
        XCTAssertEqual(CompanionHTTPRangeParser.parse(headerValue: "bytes=500-", fileSize: 1000), 500...999)
        XCTAssertEqual(CompanionHTTPRangeParser.parse(headerValue: "bytes=-120", fileSize: 1000), 880...999)
        XCTAssertNil(CompanionHTTPRangeParser.parse(headerValue: "bytes=2000-2005", fileSize: 1000))
        XCTAssertNil(CompanionHTTPRangeParser.parse(headerValue: "bytes=0-1,2-3", fileSize: 1000))

        let ffmpegPath = "/opt/homebrew/bin/ffmpeg"
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: ffmpegPath), "ffmpeg CLI not found")

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("luma_companion_\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let videoURL = dir.appendingPathComponent("companion_sample.mp4")
        let gen = Process()
        gen.executableURL = URL(fileURLWithPath: ffmpegPath)
        gen.arguments = [
            "-y",
            "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24:duration=1.5",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=1.5",
            "-c:v", "h264_videotoolbox", "-b:v", "400k",
            "-c:a", "aac", "-b:a", "96k",
            "-movflags", "+faststart",
            videoURL.path
        ]
        try gen.run()
        gen.waitUntilExit()
        XCTAssertEqual(gen.terminationStatus, 0)

        let expectedData = try Data(contentsOf: videoURL)
        let server = CompanionMediaServer(
            historyStore: nil,
            serverName: "Test Mac",
            advertiseBonjour: false,
            loadPersistedFolders: false
        )
        server.addSharedFolder(dir)
        server.start(port: 0)
        defer { server.stop() }

        XCTAssertTrue(server.isRunning)
        let port = server.listeningPort
        XCTAssertGreaterThan(port, 0)

        let localBase = URL(string: "http://127.0.0.1:\(port)")!
        let (catalogData, catalogResp) = try await URLSession.shared.data(from: localBase.appendingPathComponent("api/catalog"))
        XCTAssertEqual((catalogResp as? HTTPURLResponse)?.statusCode, 200)

        let catalog = try JSONDecoder().decode(CompanionCatalogResponse.self, from: catalogData)
        XCTAssertEqual(catalog.serverName, "Test Mac")
        XCTAssertEqual(catalog.items.count, 1)
        let item = try XCTUnwrap(catalog.items.first)
        XCTAssertEqual(item.sizeBytes, Int64(expectedData.count))

        let streamURL = localBase.appendingPathComponent(item.mediaPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
        var rangeReq = URLRequest(url: streamURL)
        rangeReq.setValue("bytes=100-355", forHTTPHeaderField: "Range")
        let (chunkData, rangeResp) = try await URLSession.shared.data(for: rangeReq)
        let httpRange = try XCTUnwrap(rangeResp as? HTTPURLResponse)
        XCTAssertEqual(httpRange.statusCode, 206)
        XCTAssertEqual(chunkData, expectedData.subdata(in: 100..<356))

        let demuxer = Demuxer()
        let meta = try demuxer.open(url: streamURL)
        XCTAssertFalse(meta.videoTracks.isEmpty)
        demuxer.close()
    }
}
