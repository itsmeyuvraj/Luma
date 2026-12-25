import AVFoundation
import CFFmpeg
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers
import XCTest
@testable import LumaCore

final class FeatureSuiteTests: XCTestCase {
    private static let ffmpegPath = "/opt/homebrew/bin/ffmpeg"

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("luma_features_\(UUID().uuidString)", isDirectory: true)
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
            let msg = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTFail("ffmpeg failed (\(proc.terminationStatus)): \(msg)")
        }
    }

    private func makeLetterboxedBGRABuffer(
        width: Int,
        height: Int,
        barRows: Int,
        patternBrightness: UInt8 = 210
    ) throws -> CVPixelBuffer {
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &pbOut
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOut)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        if let base = CVPixelBufferGetBaseAddress(pb) {
            let bpr = CVPixelBufferGetBytesPerRow(pb)
            let ptr = base.assumingMemoryBound(to: UInt8.self)
            for y in 0..<height {
                let inBar = y < barRows || y >= (height - barRows)
                for x in 0..<width {
                    let off = y * bpr + x * 4
                    if inBar {
                        ptr[off] = 4
                        ptr[off + 1] = 4
                        ptr[off + 2] = 4
                    } else {
                        let checker = ((x / 4 + y / 4) & 1) == 0 ? patternBrightness : UInt8(patternBrightness / 3)
                        ptr[off] = checker
                        ptr[off + 1] = UInt8(min(255, Int(checker) + 12))
                        ptr[off + 2] = UInt8(max(0, Int(checker) - 18))
                    }
                    ptr[off + 3] = 255
                }
            }
        }
        return pb
    }

    private func makeP010PixelBuffer(
        width: Int,
        height: Int,
        yVal10: UInt16 = 740,
        cbVal10: UInt16 = 420,
        crVal10: UInt16 = 690
    ) throws -> CVPixelBuffer {
        var pbOut: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            [kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
            &pbOut
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pb = try XCTUnwrap(pbOut)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        if let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) {
            let yBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            for row in 0..<height {
                let rowPtr = yBase.advanced(by: row * yBpr).assumingMemoryBound(to: UInt16.self)
                for col in 0..<width {
                    let mod = UInt16(((col / 8 + row / 8) & 1) == 0 ? yVal10 : max(128, yVal10 - 220))
                    rowPtr[col] = mod << 6
                }
            }
        }
        if let uvBase = CVPixelBufferGetBaseAddressOfPlane(pb, 1) {
            let uvBpr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
            let uvH = max(1, height / 2)
            let uvW = max(1, width / 2)
            for row in 0..<uvH {
                let rowPtr = uvBase.advanced(by: row * uvBpr).assumingMemoryBound(to: UInt16.self)
                for col in 0..<uvW {
                    rowPtr[col * 2] = cbVal10 << 6
                    rowPtr[col * 2 + 1] = crVal10 << 6
                }
            }
        }
        return pb
    }

    private func makeDecodedFrame(
        pb: CVPixelBuffer,
        colorInfo: VideoColorInfo = .defaultSDR
    ) -> DecodedVideoFrame {
        DecodedVideoFrame(
            storage: .pixelBuffer(PixelBufferBox(pb)),
            pts: 0.0,
            duration: 1.0 / 24.0,
            epoch: 1,
            width: CVPixelBufferGetWidth(pb),
            height: CVPixelBufferGetHeight(pb),
            isHardware: true,
            bitDepth: 10,
            colorInfo: colorInfo
        )
    }

    private func readFloat16Pixels(_ tex: MTLTexture) -> [Float16] {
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

    // MARK: - 1. MetalFX Spatial Upscaling, Cinema Shaders & Auto Black-Bar Crop

    func testMetalFXCinemaShadersAndAutoBlackBarCrop() throws {
        // Bypass guarantees identical to Lanczos-3 on 1:1 / downscale
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .metalFX, videoWidth: 1920, videoHeight: 1080,
                drawableWidth: 1920, drawableHeight: 1080, aspectRatioMode: .original
            ),
            .bilinear
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .metalFX, videoWidth: 3840, videoHeight: 2160,
                drawableWidth: 1920, drawableHeight: 1080, aspectRatioMode: .original
            ),
            .bilinear
        )
        XCTAssertEqual(
            MetalVideoRenderer.effectiveScalingMode(
                .metalFX, videoWidth: 1280, videoHeight: 720,
                drawableWidth: 2560, drawableHeight: 1440, aspectRatioMode: .original
            ),
            MetalVideoRenderer.isMetalFXSupported ? .metalFX : .lanczos3
        )

        let renderer = try XCTUnwrap(MetalVideoRenderer())
        let pb = try makeLetterboxedBGRABuffer(width: 320, height: 180, barRows: 24)
        let frame = makeDecodedFrame(pb: pb)

        // Black bar crop tracker requires 3 confirming samples (hysteresis) and ignores fade-to-black frames
        let tracker = BlackBarCropTracker()
        for _ in 0..<3 {
            _ = tracker.updateIfNeeded(frame: frame, forceSample: true)
        }
        XCTAssertGreaterThan(tracker.activeCrop.y, 0.08)
        XCTAssertLessThan(tracker.activeCrop.height, 0.85)
        let lockedCrop = tracker.activeCrop

        let blackPB = try makeLetterboxedBGRABuffer(width: 320, height: 180, barRows: 90, patternBrightness: 4)
        let blackFrame = makeDecodedFrame(pb: blackPB)
        let afterFade = tracker.updateIfNeeded(frame: blackFrame, forceSample: true)
        XCTAssertEqual(afterFade, lockedCrop, "Fade-to-black frames must not cause crop jitter")

        // Render upscaled onto wide active aspect (960x396) with Debanding + CAS + Anime Restore + MetalFX + Crop
        let enh = VideoEnhancementSettings(
            debandStrength: 0.6,
            casSharpness: 0.7,
            animeRestoreStrength: 0.5,
            autoCropBlackBars: true
        )
        let upResult = try XCTUnwrap(renderer.renderOffscreenWithTimings(
            frame: frame,
            targetSize: CGSize(width: 960, height: 396),
            edrHeadroom: 1.5,
            scalingMode: .metalFX,
            enhancements: enh,
            cropRect: lockedCrop
        ))
        XCTAssertEqual(upResult.texture.width, 960)
        XCTAssertEqual(upResult.texture.height, 396)

        let baselineTex = try XCTUnwrap(renderer.renderOffscreen(
            frame: frame,
            targetSize: CGSize(width: 960, height: 396),
            edrHeadroom: 1.5,
            scalingMode: .bilinear,
            enhancements: .default,
            cropRect: .full
        ))

        let pxUp = readFloat16Pixels(upResult.texture)
        let pxBase = readFloat16Pixels(baselineTex)
        XCTAssertFalse(pxUp.contains { Float($0).isNaN || Float($0).isInfinite })
        var maxDiff: Float = 0
        for i in stride(from: 0, to: pxUp.count, by: 4) {
            maxDiff = max(maxDiff, abs(Float(pxUp[i]) - Float(pxBase[i])))
            maxDiff = max(maxDiff, abs(Float(pxUp[i + 1]) - Float(pxBase[i + 1])))
            maxDiff = max(maxDiff, abs(Float(pxUp[i + 2]) - Float(pxBase[i + 2])))
        }
        XCTAssertGreaterThan(maxDiff, 0.02, "Shader enhancements + crop + upscaling should visibly transform pixels")
    }

    // MARK: - 2. Dolby Vision P5 / P8.1 Dynamic Mapping & GPU Color Scopes

    func testDolbyVisionP5AndP81DynamicMappingAndGPUColorScopes() throws {
        let renderer = try XCTUnwrap(MetalVideoRenderer())
        let pb = try makeP010PixelBuffer(width: 256, height: 144, yVal10: 760, cbVal10: 410, crVal10: 700)

        let yccToRGB: [Float] = [
            1.0, 0.0, 1.5748,
            1.0, -0.1873, -0.4681,
            1.0, 1.8556, 0.0
        ]
        let rgbToLMS: [Float] = [
            0.41222147, 0.53633253, 0.05144599,
            0.21190350, 0.68069955, 0.10739696,
            0.08830246, 0.28171884, 0.62997870
        ]
        var polyCoefs = [Float](repeating: 0, count: 24 * 3)
        // Identity polynomial C0=0, C1=1, C2=0 for piece 0 on each of 3 components
        polyCoefs[0 * 3 + 1] = 1.0
        polyCoefs[24 + 0 * 3 + 1] = 1.0
        polyCoefs[48 + 0 * 3 + 1] = 1.0

        let doviP5 = DolbyVisionFrameData(
            profile: 5,
            hasPolynomialReshape: true,
            hasColorMatrices: true,
            yccToRGB: yccToRGB,
            yccOffset: [0.0625, 0.5, 0.5],
            rgbToLMS: rgbToLMS,
            numPivots: [2, 2, 2],
            pivots: [0, 1, 0, 0, 0, 0, 0, 0, 0,
                     0, 1, 0, 0, 0, 0, 0, 0, 0,
                     0, 1, 0, 0, 0, 0, 0, 0, 0],
            polyCoefs: polyCoefs,
            trimSlope: 1.05,
            trimOffset: 0.02,
            trimPower: 1.0,
            targetMaxNits: 1000,
            sourceMaxNits: 1000
        )

        let p5Color = VideoColorInfo(
            range: .full,
            matrix: .bt2020,
            transfer: .pq,
            isWideGamutBT2020: true,
            masteringMaxLuminance: 1000,
            masteringMinLuminance: 0.005,
            maxCLL: 0,
            maxFALL: 0,
            dovi: doviP5
        )
        let p5Frame = makeDecodedFrame(pb: pb, colorInfo: p5Color)
        let p5Res = try XCTUnwrap(renderer.renderOffscreenWithScopes(
            frame: p5Frame,
            targetSize: CGSize(width: 256, height: 144),
            edrHeadroom: 2.0,
            captureScopes: true
        ))
        let snap = try XCTUnwrap(p5Res.scopes)
        XCTAssertEqual(snap.columns, 128)
        XCTAssertEqual(snap.rows, 64)
        XCTAssertEqual(snap.lumaWaveform.count, 128 * 64)
        XCTAssertGreaterThan(snap.lumaWaveform.filter { $0 > 0 }.count, 10)
        XCTAssertGreaterThan(snap.redParade.filter { $0 > 0 }.count, 10)
        XCTAssertGreaterThan(snap.greenParade.filter { $0 > 0 }.count, 10)
        XCTAssertGreaterThan(snap.blueParade.filter { $0 > 0 }.count, 10)

        let p5Pixels = readFloat16Pixels(p5Res.texture)
        XCTAssertFalse(p5Pixels.contains { Float($0).isNaN || Float($0).isInfinite })

        // Compare P8.1 trim vs plain PQ
        let p81Color = VideoColorInfo(
            range: .limited,
            matrix: .bt2020,
            transfer: .pq,
            isWideGamutBT2020: true,
            masteringMaxLuminance: 1000,
            masteringMinLuminance: 0.005,
            maxCLL: 1000,
            maxFALL: 400,
            dovi: DolbyVisionFrameData(
                profile: 8,
                hasPolynomialReshape: false,
                hasColorMatrices: false,
                yccToRGB: yccToRGB,
                yccOffset: [0, 0, 0],
                rgbToLMS: rgbToLMS,
                numPivots: [0, 0, 0],
                pivots: [Float](repeating: 0, count: 27),
                polyCoefs: polyCoefs,
                trimSlope: 1.25,
                trimOffset: 0.05,
                trimPower: 1.1,
                targetMaxNits: 1000,
                sourceMaxNits: 4000,
                hasHDR10Plus: true,
                hdr10PlusMaxNits: 2400
            )
        )
        let p81Tex = try XCTUnwrap(renderer.renderOffscreen(
            frame: makeDecodedFrame(pb: pb, colorInfo: p81Color),
            targetSize: CGSize(width: 256, height: 144),
            edrHeadroom: 2.0
        ))
        let plainPQTex = try XCTUnwrap(renderer.renderOffscreen(
            frame: makeDecodedFrame(pb: pb, colorInfo: VideoColorInfo(
                range: .limited, matrix: .bt2020, transfer: .pq,
                isWideGamutBT2020: true, masteringMaxLuminance: 1000,
                masteringMinLuminance: 0.005, maxCLL: 1000, maxFALL: 400
            )),
            targetSize: CGSize(width: 256, height: 144),
            edrHeadroom: 2.0
        ))
        let p81Px = readFloat16Pixels(p81Tex)
        let plainPx = readFloat16Pixels(plainPQTex)
        var maxP81Diff: Float = 0
        for i in stride(from: 0, to: p81Px.count, by: 4) {
            maxP81Diff = max(maxP81Diff, abs(Float(p81Px[i]) - Float(plainPx[i])))
            maxP81Diff = max(maxP81Diff, abs(Float(p81Px[i + 1]) - Float(plainPx[i + 1])))
            maxP81Diff = max(maxP81Diff, abs(Float(p81Px[i + 2]) - Float(plainPx[i + 2])))
        }
        XCTAssertGreaterThan(maxP81Diff, 0.005)
        _ = (yccToRGB, rgbToLMS)
    }

    // MARK: - 3. Audio Mixer, DRC Soft Limiter, Downmix & Multichannel 8ch SPSC Ring

    func testAudioMixerDRCSoftLimiterAnd8ChannelSPSC() throws {
        XCTAssertEqual(AudioPreset.isoBandFrequencies.count, 10)
        XCTAssertEqual(AudioPreset.dialogueBoost.defaultBandGains.count, 10)
        XCTAssertTrue(AudioPreset.nightMode.enablesNightDRC)

        // Test Night Mode DRC + soft limiter keeps hot signals <= 1.0 and lifts quiet dialogue
        let frames = 2048
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            left[i] = i < 1024 ? 0.02 : 2.5
            right[i] = i < 1024 ? -0.02 : -2.5
        }
        var env: Float = 0.0
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                let ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { chPtrs in
                    AudioEngine.applyDRCAndSoftLimiter(
                        channelBuffers: chPtrs,
                        frameCount: frames,
                        preampDB: 6.0,
                        nightModeDRC: true,
                        envelope: &env,
                        sampleRate: 48_000
                    )
                }
            }
        }
        // Quiet region lifted from 0.02 while hot spike safely soft-limited under 1.0
        XCTAssertGreaterThan(abs(left[100]), 0.04)
        XCTAssertLessThanOrEqual(left.map { abs($0) }.max() ?? 99, 1.0001)
        XCTAssertLessThanOrEqual(right.map { abs($0) }.max() ?? 99, 1.0001)

        // Test 8-channel (7.1) SPSC ring write & deinterleaved read across wraparound
        let ring = SPSCAudioRingBuffer(capacityFrames: 32, channels: 8, maxChannels: 8, sampleRate: 48_000)
        var interleaved = [Float](repeating: 0, count: 24 * 8)
        for f in 0..<24 {
            for c in 0..<8 {
                interleaved[f * 8 + c] = Float(f * 10 + c)
            }
        }
        let w1 = interleaved.withUnsafeBufferPointer {
            ring.write(samples: $0.baseAddress!, frameCount: 24, chunkStartPTS: 0.0, epoch: 1)
        }
        XCTAssertEqual(w1, 24)

        let rawPtrs = (0..<8).map { _ -> UnsafeMutablePointer<Float> in
            let p = UnsafeMutablePointer<Float>.allocate(capacity: 32)
            p.initialize(repeating: -1, count: 32)
            return p
        }
        defer {
            for p in rawPtrs { p.deallocate() }
        }
        let readCount = rawPtrs.withUnsafeBufferPointer { buf in
            ring.readDeinterleaved(into: buf, frameCount: 16)
        }
        XCTAssertEqual(readCount, 16)
        XCTAssertEqual(rawPtrs[7][15], Float(15 * 10 + 7))

        // Test AudioEngine mixer state + multichannel channel count resolution
        let engine = AudioEngine(ringBuffer: ring)
        XCTAssertGreaterThanOrEqual(engine.resolvedOutputChannelCount(for: .stereoMix, sourceAudioChannels: 8), 2)
        XCTAssertGreaterThanOrEqual(engine.hardwareOutputChannelCount, 2)
        XCTAssertEqual(AudioEngine.mediaLatencySeconds(wallLatency: 0.04, rate: 2.0), 0.08, accuracy: 1e-6)
        var st = AudioMixerState.default
        st.preset = .dialogueBoost
        st.preampDB = 4.0
        st.nightModeDRC = true
        engine.applyMixerState(st, targetGraphChannels: 2)
    }

    // MARK: - 4. Dual Bilingual Subtitles, Rich ASS Styling & Word Lookup Tokens

    func testBilingualSubtitlesASSStylingAndWordTokens() throws {
        let assScript = """
        [Script Info]
        PlayResX: 1280
        PlayResY: 720

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:01.00,0:00:04.50,Default,,0,0,0,,{\\an8}{\\pos(640,120)}{\\b1\\i1\\c&H0080FF&}Ephemeral{\\r} radiance
        """
        let primaryCues = SubtitleParser.parse(content: assScript)
        XCTAssertEqual(primaryCues.count, 1)
        let cue = primaryCues[0]
        XCTAssertEqual(cue.text, "Ephemeral radiance")
        XCTAssertEqual(cue.assAlignment, 8)
        XCTAssertNotNil(cue.assNormalizedPos)
        XCTAssertEqual(cue.assNormalizedPos?.x ?? 0, 0.5, accuracy: 0.01)
        XCTAssertTrue(cue.styleSpans.contains(where: { $0.isBold && $0.isItalic && $0.hexRGB == 0xFF8000 }))

        let dir = try makeTempDir()
        let srt1 = dir.appendingPathComponent("primary.ass")
        let srt2 = dir.appendingPathComponent("secondary.srt")
        try assScript.write(to: srt1, atomically: true, encoding: .utf8)
        try """
        1
        00:00:01,000 --> 00:00:04,500
        Resplandor efímero
        """.write(to: srt2, atomically: true, encoding: .utf8)

        let subEngine = SubtitleEngine(packetQueue: PacketQueue(maxBytes: 1_048_576))
        try subEngine.loadExternalFile(at: srt1)
        try subEngine.loadSecondaryExternalFile(at: srt2)
        XCTAssertEqual(subEngine.activeCue(at: 2.0)?.text, "Ephemeral radiance")
        XCTAssertEqual(subEngine.activeSecondaryCue(at: 2.0)?.text, "Resplandor efímero")

        let raster = SubtitleRasterizer.render(cue: cue, maxWidth: 960, fontSize: 30)
        XCTAssertNotNil(raster)

        let tokens = SubtitleRasterizer.wordTokens(cue: cue, maxWidth: 960, fontSize: 30)
        XCTAssertEqual(tokens.map { $0.word }, ["Ephemeral", "radiance"])
        XCTAssertLessThan(tokens[0].normalizedX, tokens[1].normalizedX)
        for tok in tokens {
            XCTAssertGreaterThanOrEqual(tok.normalizedX, 0.0)
            XCTAssertLessThanOrEqual(tok.normalizedX + tok.normalizedWidth, 1.05)
        }

        let bilingual = SubtitleAIService.formatBilingualSRT(
            primary: primaryCues,
            secondary: subEngine.currentSecondaryTextCues()
        )
        XCTAssertTrue(bilingual.contains("Ephemeral radiance"))
        XCTAssertTrue(bilingual.contains("Resplandor efímero"))

        // Verify all 9 ASS numpad alignment positions (\an1..9)
        let bl = MetalVideoRenderer.assAlignedSubtitleOrigin(normWidth: 0.2, normHeight: 0.08, assAlignment: 1)
        let bc = MetalVideoRenderer.assAlignedSubtitleOrigin(normWidth: 0.2, normHeight: 0.08, assAlignment: 2)
        let br = MetalVideoRenderer.assAlignedSubtitleOrigin(normWidth: 0.2, normHeight: 0.08, assAlignment: 3)
        let mc = MetalVideoRenderer.assAlignedSubtitleOrigin(normWidth: 0.2, normHeight: 0.08, assAlignment: 5)
        let tl = MetalVideoRenderer.assAlignedSubtitleOrigin(normWidth: 0.2, normHeight: 0.08, assAlignment: 7)
        let tr = MetalVideoRenderer.assAlignedSubtitleOrigin(normWidth: 0.2, normHeight: 0.08, assAlignment: 9)

        XCTAssertLessThan(bl.x, bc.x)
        XCTAssertLessThan(bc.x, br.x)
        XCTAssertEqual(bl.y, bc.y, accuracy: 0.001)
        XCTAssertEqual(bc.y, br.y, accuracy: 0.001)
        XCTAssertGreaterThan(bc.y, mc.y)
        XCTAssertGreaterThan(mc.y, tl.y)
        XCTAssertEqual(tl.x, bl.x, accuracy: 0.001)
        XCTAssertEqual(tr.x, br.x, accuracy: 0.001)
        XCTAssertEqual(tl.y, tr.y, accuracy: 0.001)
    }

    // MARK: - 5. Semantic Subtitle & Chapter Search + Fast MKV Index

    func testSemanticSearchAndFastSubtitleExtraction() throws {
        let primary = [
            SubtitleCue(startTime: 12.0, endTime: 15.0, text: "Meet me at the Café Noir"),
            SubtitleCue(startTime: 48.0, endTime: 52.0, text: "Quantum optical shader pass")
        ]
        let secondary = [
            SubtitleCue(startTime: 12.0, endTime: 15.0, text: "Nos vemos en el Café Noir")
        ]
        let chapters = [
            ChapterInfo(id: 0, title: "Cafe Opening Prologue", startTime: 0.0, endTime: 30.0)
        ]

        let hits = SubtitleSearchIndex.search(
            query: "cafe",
            primaryCues: primary,
            secondaryCues: secondary,
            chapters: chapters
        )
        XCTAssertGreaterThanOrEqual(hits.count, 3)
        XCTAssertTrue(hits[0].isChapter)
        XCTAssertEqual(hits[0].timestamp, 0.0, accuracy: 0.01)

        try requireFFmpeg()
        let dir = try makeTempDir()
        let srtURL = dir.appendingPathComponent("sub.srt")
        try """
        1
        00:00:00,200 --> 00:00:01,500
        First embedded line

        2
        00:00:01,700 --> 00:00:03,000
        Second embedded line
        """.write(to: srtURL, atomically: true, encoding: .utf8)

        let mkvURL = dir.appendingPathComponent("indexed.mkv")
        try runFFmpeg([
            "-f", "lavfi", "-i", "color=c=navy:s=160x90:d=3.5",
            "-i", srtURL.path,
            "-c:v", "libx264", "-c:s", "srt",
            "-map", "0:v", "-map", "1:0",
            mkvURL.path
        ])

        let demuxer = Demuxer()
        defer { demuxer.close() }
        let meta = try demuxer.open(url: mkvURL)
        let subIdx = try XCTUnwrap(meta.subtitleTracks.first?.id)
        let extracted = SubtitleEngine.extractAllTextCues(from: mkvURL, streamIndex: subIdx)
        XCTAssertEqual(extracted.count, 2)
        XCTAssertTrue(extracted[0].text.contains("First embedded line"))
        XCTAssertTrue(extracted[1].text.contains("Second embedded line"))
    }

    // MARK: - 6. Waveform Envelope, Silence Skip & Intro Skip Detection

    func testWaveformEnvelopeSilencesIntroSkipAndDiskCache() throws {
        // Silence detector: -42 dBFS threshold + ±150ms speech padding
        let quiet = [Float](repeating: 0.001, count: 40) // 4.0s at 0.1s/bin
        let loud = [Float](repeating: 0.4, count: 20)    // 2.0s
        let intervals = AudioTrackExtractor.detectSilenceIntervals(
            fineRMS: loud + quiet + loud,
            windowDuration: 0.1,
            thresholdDB: -42.0,
            minSilenceDuration: 1.2,
            speechPadding: 0.15
        )
        XCTAssertEqual(intervals.count, 1)
        XCTAssertEqual(intervals[0].start, 2.15, accuracy: 0.02)
        XCTAssertEqual(intervals[0].end, 5.85, accuracy: 0.02)

        // Chapter-based intro & credits detection
        let introChapters = [
            ChapterInfo(id: 0, title: "Opening Theme", startTime: 10.0, endTime: 95.0),
            ChapterInfo(id: 1, title: "Act I", startTime: 95.0, endTime: 1200.0),
            ChapterInfo(id: 2, title: "End Credits", startTime: 1200.0, endTime: 1280.0)
        ]
        let introHit = AudioTrackExtractor.detectIntroSkipWindow(
            chapters: introChapters,
            silenceIntervals: [],
            currentTime: 22.0,
            duration: 1280.0
        )
        XCTAssertEqual(introHit?.targetTime, 95.0)
        XCTAssertEqual(introHit?.label, "Skip Intro")

        let creditsHit = AudioTrackExtractor.detectIntroSkipWindow(
            chapters: introChapters,
            silenceIntervals: [],
            currentTime: 1210.0,
            duration: 1280.0
        )
        XCTAssertEqual(creditsHit?.targetTime, 1280.0)
        XCTAssertEqual(creditsHit?.label, "Skip Credits")

        // Full FFmpeg audio extraction into waveform envelope + disk cache round-trip
        try requireFFmpeg()
        let dir = try makeTempDir()
        let audioMP4 = dir.appendingPathComponent("waveform_test.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "sine=frequency=440:duration=2",
            "-f", "lavfi", "-i", "anullsrc=r=48000:cl=stereo:d=2.5",
            "-f", "lavfi", "-i", "sine=frequency=660:duration=2",
            "-filter_complex", "[0:a][1:a][2:a]concat=n=3:v=0:a=1[a]",
            "-map", "[a]", "-c:a", "aac",
            audioMP4.path
        ])

        let env = try AudioTrackExtractor.extractWaveformAndSilences(from: audioMP4, targetBuckets: 120)
        XCTAssertGreaterThanOrEqual(env.buckets.count, 32)
        XCTAssertGreaterThan(env.duration, 5.5)
        XCTAssertEqual(env.silenceIntervals.count, 1)
        XCTAssertGreaterThan(env.silenceIntervals[0].start, 1.9)
        XCTAssertLessThan(env.silenceIntervals[0].end, 4.6)

        let store = PlaybackHistoryStore(storeURL: dir.appendingPathComponent("history.json"))
        store.saveCachedWaveform(env, for: audioMP4)
        store.flush()
        // Wait briefly for async ioQueue write
        for _ in 0..<20 where store.loadCachedWaveform(for: audioMP4) == nil {
            Thread.sleep(forTimeInterval: 0.025)
        }
        let reloaded = try XCTUnwrap(store.loadCachedWaveform(for: audioMP4))
        XCTAssertEqual(reloaded.buckets.count, env.buckets.count)
        XCTAssertEqual(reloaded.silenceIntervals.count, 1)
    }

    // MARK: - 7. A-B Loop Lossless Copy, Animated GIF & SDR Tone-Mapped MP4 Export

    func testABLoopLosslessGIFAndSDRMP4Export() async throws {
        try requireFFmpeg()
        let dir = try makeTempDir()
        let srcMP4 = dir.appendingPathComponent("export_src.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc2=s=320x180:r=24:d=5",
            "-f", "lavfi", "-i", "sine=frequency=523:duration=5",
            "-c:v", "libx264", "-g", "24", "-pix_fmt", "yuv420p",
            "-c:a", "aac", "-shortest",
            srcMP4.path
        ])

        let cues = [SubtitleCue(startTime: 1.0, endTime: 4.0, text: "Clip Export Test")]

        // 1. Lossless MP4 remux copy
        let losslessOut = dir.appendingPathComponent("clip_lossless.mp4")
        let losslessURL = try await ClipExporter.export(request: ClipExportRequest(
            sourceURL: srcMP4,
            outputURL: losslessOut,
            startTime: 1.0,
            endTime: 3.5,
            preset: .losslessMP4
        ))
        let losslessDemuxer = Demuxer()
        defer { losslessDemuxer.close() }
        let losslessMeta = try losslessDemuxer.open(url: losslessURL)
        XCTAssertFalse(losslessMeta.videoTracks.isEmpty)
        XCTAssertGreaterThan(losslessMeta.duration, 1.0)

        // 2. Animated GIF with burned-in subtitles
        let gifOut = dir.appendingPathComponent("clip_sub.gif")
        let gifURL = try await ClipExporter.export(request: ClipExportRequest(
            sourceURL: srcMP4,
            outputURL: gifOut,
            startTime: 1.2,
            endTime: 2.2,
            preset: .animatedGIF,
            maxHeight: 180,
            gifFPS: 8,
            burnInSubtitles: true,
            subtitleCues: cues
        ))
        let gifSrc = try XCTUnwrap(CGImageSourceCreateWithURL(gifURL as CFURL, nil))
        XCTAssertGreaterThanOrEqual(CGImageSourceGetCount(gifSrc), 4)

        // 3. Tone-mapped BT.709 H.264 MP4
        let sdrOut = dir.appendingPathComponent("clip_sdr.mp4")
        let sdrURL = try await ClipExporter.export(request: ClipExportRequest(
            sourceURL: srcMP4,
            outputURL: sdrOut,
            startTime: 1.0,
            endTime: 2.5,
            preset: .sdrH264MP4,
            maxHeight: 180,
            burnInSubtitles: true,
            subtitleCues: cues
        ))
        let sdrDemuxer = Demuxer()
        defer { sdrDemuxer.close() }
        let sdrMeta = try sdrDemuxer.open(url: sdrURL)
        XCTAssertFalse(sdrMeta.videoTracks.isEmpty)
        XCTAssertFalse(sdrMeta.audioTracks.isEmpty)
        XCTAssertGreaterThan(sdrMeta.duration, 0.8)
    }

    // MARK: - 8. Zero-Config LAN Watch Together Protocol, PIN, Fingerprint & Drift

    func testWatchPartyProtocolPINFingerprintAndDriftLock() throws {
        // Drift governor convergence laws
        let rttTarget = WatchPartyDriftController.compensatedHostPTS(
            hostPTS: 10.0, hostIsPlaying: true, hostRate: 1.0, rttSeconds: 0.080
        )
        XCTAssertEqual(rttTarget, 10.04, accuracy: 1e-4)

        let ahead = WatchPartyDriftController.evaluate(localPTS: 10.065, targetHostPTS: 10.0, hostRate: 1.0, currentlyNudged: false)
        XCTAssertEqual(ahead.action, .nudgeRate(0.98))

        let behind = WatchPartyDriftController.evaluate(localPTS: 9.93, targetHostPTS: 10.0, hostRate: 1.0, currentlyNudged: false)
        XCTAssertEqual(behind.action, .nudgeRate(1.02))

        let settled = WatchPartyDriftController.evaluate(localPTS: 10.015, targetHostPTS: 10.0, hostRate: 1.0, currentlyNudged: true)
        XCTAssertEqual(settled.action, .restoreBaseRate(1.0))

        let jump = WatchPartyDriftController.evaluate(localPTS: 11.2, targetHostPTS: 10.0, hostRate: 1.0, currentlyNudged: false)
        XCTAssertEqual(jump.action, .hardSeek(10.0))

        // Partial SHA-256 fingerprint match + mismatch across 256 KB files
        let dir = try makeTempDir()
        let fileA = dir.appendingPathComponent("movie_a.mkv")
        let fileB = dir.appendingPathComponent("movie_b.mkv")
        var bytes = Data(repeating: 0x42, count: 256 * 1024)
        try bytes.write(to: fileA)
        bytes[128 * 1024] = 0x99
        try bytes.write(to: fileB)

        let fpA1 = try XCTUnwrap(MediaFingerprint.compute(for: fileA))
        let fpA2 = try XCTUnwrap(MediaFingerprint.compute(for: fileA))
        let fpB = try XCTUnwrap(MediaFingerprint.compute(for: fileB))
        XCTAssertEqual(fpA1, fpA2)
        XCTAssertNotEqual(fpA1, fpB)

        // End-to-end InMemoryWatchPartyHub: wrong PIN rejection -> valid PIN join -> sync + seek
        let hub = InMemoryWatchPartyHub()
        hub.simulatedOneWayDelaySeconds = 0.025 // 50ms RTT

        let host = WatchPartyService(peerName: "HostMac", transport: hub.makeTransport(name: "Host"))
        let guest = WatchPartyService(peerName: "GuestMac", transport: hub.makeTransport(name: "Guest"))
        defer {
            guest.leaveRoom()
            host.leaveRoom()
        }

        host.localMediaFingerprintProvider = { fpA1 }
        host.localPlaybackStateProvider = { (pts: 42.0, isPlaying: true, rate: 1.0) }
        guest.localMediaFingerprintProvider = { fpA2 }
        guest.localPlaybackStateProvider = { (pts: 42.0, isPlaying: true, rate: 1.0) }

        final class SyncCapture: @unchecked Sendable {
            var lastSeek: (Double, Bool, Double)?
        }
        let capture = SyncCapture()
        guest.onApplyRemoteSeek = { pts, playing, rate in
            capture.lastSeek = (pts, playing, rate)
        }

        host.hostRoom(roomName: "Studio", pin: "4242")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        guest.startDiscovery()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        let room = try XCTUnwrap(guest.discoveredRooms.first)

        // Wrong PIN rejected (and preserves error reason after transitioning back to .idle)
        guest.joinRoom(room, pin: "0000")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(guest.role, .idle)
        XCTAssertEqual(guest.statusMessage, "Wrong room passcode.")

        // Valid PIN accepted & receives host state
        guest.joinRoom(room, pin: "4242")
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(guest.role, .joined)
        XCTAssertEqual(capture.lastSeek?.0 ?? -1, 42.0, accuracy: 0.01)

        // Host seek broadcasts to guest
        host.broadcastHostSeek(targetPTS: 120.5, isPlaying: false, rate: 1.0)
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(capture.lastSeek?.0 ?? -1, 120.5, accuracy: 0.01)
        XCTAssertEqual(capture.lastSeek?.1, false)

        // Host leaving preserves disconnect message on guest
        host.leaveRoom()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.15))
        XCTAssertEqual(guest.role, .idle)
        XCTAssertEqual(guest.statusMessage, "Disconnected from host.")

        // Fresh browser clears transient scanning status on stopDiscoveryIfIdle()
        let observer = WatchPartyService(peerName: "ObserverMac", transport: hub.makeTransport(name: "Observer"))
        observer.startDiscovery()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertEqual(observer.statusMessage, "Looking for nearby Watch Together rooms…")
        observer.stopDiscoveryIfIdle()
        RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        XCTAssertTrue(observer.statusMessage.isEmpty)
    }

    func testThumbnailBatchQueueAndUncappedSourceExportHeight() throws {
        let req = ClipExportRequest(
            sourceURL: URL(fileURLWithPath: "/tmp/dummy.mp4"),
            outputURL: URL(fileURLWithPath: "/tmp/out.mp4"),
            startTime: 0,
            endTime: 5,
            preset: .sdrH264MP4,
            maxHeight: 0
        )
        XCTAssertEqual(req.maxHeight, 0)

        try requireFFmpeg()
        let dir = try makeTempDir()
        let mp4 = dir.appendingPathComponent("batch.mp4")
        try runFFmpeg([
            "-f", "lavfi", "-i", "testsrc=size=320x180:rate=24:duration=3.5",
            "-pix_fmt", "yuv420p", "-c:v", "libx264", "-preset", "ultrafast",
            mp4.path
        ])

        let generator = ThumbnailGenerator()
        generator.open(url: mp4, targetWidth: 160)
        defer { generator.close() }

        final class ImageBox: @unchecked Sendable {
            private let lock = NSLock()
            var validCount = 0
            var totalDone = 0
            func record(hasImage: Bool) {
                lock.lock()
                if hasImage { validCount += 1 }
                totalDone += 1
                lock.unlock()
            }
            func snapshot() -> (done: Int, valid: Int) {
                lock.lock()
                defer { lock.unlock() }
                return (totalDone, validCount)
            }
        }
        let box = ImageBox()
        for ts in [0.5, 1.5, 2.5] {
            generator.requestThumbnail(at: ts, coalesce: false) { _, img in
                box.record(hasImage: img != nil)
            }
        }
        let deadline = Date(timeIntervalSinceNow: 8.0)
        while Date() < deadline && box.snapshot().done < 3 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
        }
        let snap = box.snapshot()
        XCTAssertEqual(snap.done, 3)
        XCTAssertEqual(snap.valid, 3)
    }
}
