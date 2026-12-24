import CFFmpeg
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
#if canImport(MetalFX)
import MetalFX
#endif
import QuartzCore
import UniformTypeIdentifiers

private struct VideoRenderUniforms {
    var videoScale: SIMD2<Float>
    var planeMode: Int32
    var colorRange: Int32
    var colorMatrix: Int32
    var transfer: Int32
    var isWideGamutBT2020: Int32
    var scalingMode: Int32
    var bitScale: Float
    var edrHeadroom: Float
    var masteringMaxNits: Float
    var hasSubtitle: Int32
    var subtitleRect: SIMD4<Float>
    var cropRect: SIMD4<Float>
    var enhancementParams: SIMD4<Float>
    var hasSecondarySub: Int32
    var doviMode: Int32
    var scopeCols: Int32
    var scopeRows: Int32
    var secondarySubRect: SIMD4<Float>
}

private typealias Float4x7 = (
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
)

private typealias Float4x18 = (
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>,
    SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>, SIMD4<Float>
)

private struct DoViFrameUniforms {
    var yccToRGBRow0: SIMD4<Float> = .zero
    var yccToRGBRow1: SIMD4<Float> = .zero
    var yccToRGBRow2: SIMD4<Float> = .zero
    var rgbToLMSRow0: SIMD4<Float> = .zero
    var rgbToLMSRow1: SIMD4<Float> = .zero
    var rgbToLMSRow2: SIMD4<Float> = .zero
    var trimParams: SIMD4<Float> = SIMD4<Float>(1, 0, 1, 0)
    var polyCounts: SIMD4<Int32> = .zero
    var pivotsPacked: Float4x7 = (.zero, .zero, .zero, .zero, .zero, .zero, .zero)
    var polyCoefsPacked: Float4x18 = (
        .zero, .zero, .zero, .zero, .zero, .zero,
        .zero, .zero, .zero, .zero, .zero, .zero,
        .zero, .zero, .zero, .zero, .zero, .zero
    )

    static let neutral = DoViFrameUniforms()

    static func build(from colorInfo: VideoColorInfo) -> (mode: Int32, uniforms: DoViFrameUniforms) {
        guard let dovi = colorInfo.dovi else {
            return (0, .neutral)
        }
        var u = DoViFrameUniforms()
        u.trimParams = SIMD4<Float>(
            dovi.trimSlope,
            dovi.trimOffset,
            dovi.trimPower,
            dovi.hasColorMatrices ? 1.0 : 0.0
        )

        if dovi.profile == 5 && dovi.hasColorMatrices && dovi.yccToRGB.count >= 9 && dovi.yccOffset.count >= 3 && dovi.rgbToLMS.count >= 9 {
            u.yccToRGBRow0 = SIMD4<Float>(dovi.yccToRGB[0], dovi.yccToRGB[1], dovi.yccToRGB[2], dovi.yccOffset[0])
            u.yccToRGBRow1 = SIMD4<Float>(dovi.yccToRGB[3], dovi.yccToRGB[4], dovi.yccToRGB[5], dovi.yccOffset[1])
            u.yccToRGBRow2 = SIMD4<Float>(dovi.yccToRGB[6], dovi.yccToRGB[7], dovi.yccToRGB[8], dovi.yccOffset[2])
            u.rgbToLMSRow0 = SIMD4<Float>(dovi.rgbToLMS[0], dovi.rgbToLMS[1], dovi.rgbToLMS[2], 0)
            u.rgbToLMSRow1 = SIMD4<Float>(dovi.rgbToLMS[3], dovi.rgbToLMS[4], dovi.rgbToLMS[5], 0)
            u.rgbToLMSRow2 = SIMD4<Float>(dovi.rgbToLMS[6], dovi.rgbToLMS[7], dovi.rgbToLMS[8], 0)

            let p0 = dovi.numPivots.count > 0 ? Int32(dovi.numPivots[0]) : 0
            let p1 = dovi.numPivots.count > 1 ? Int32(dovi.numPivots[1]) : 0
            let p2 = dovi.numPivots.count > 2 ? Int32(dovi.numPivots[2]) : 0
            u.polyCounts = SIMD4<Int32>(p0, p1, p2, dovi.hasPolynomialReshape ? 1 : 0)

            withUnsafeMutableBytes(of: &u.pivotsPacked) { raw in
                let dst = raw.bindMemory(to: Float.self)
                let count = min(dst.count, dovi.pivots.count)
                for i in 0..<count { dst[i] = dovi.pivots[i] }
            }
            withUnsafeMutableBytes(of: &u.polyCoefsPacked) { raw in
                let dst = raw.bindMemory(to: Float.self)
                let count = min(dst.count, dovi.polyCoefs.count)
                for i in 0..<count { dst[i] = dovi.polyCoefs[i] }
            }
            return (1, u)
        }

        // Profile 8.1 or HDR10+ dynamic trim
        return (2, u)
    }
}

public final class MetalVideoRenderer: @unchecked Sendable {
    private struct SoftwareTextureSlot {
        var y: MTLTexture?
        var u: MTLTexture?
        var v: MTLTexture?
    }

    private struct SubtitleTextureSlot {
        var texture: MTLTexture?
        var cachedCueID: UUID?
        var cachedText: String = ""
        var cachedWidth: Int = 0
        var cachedSize: CGSize = .zero
        var cachedScale: Float = 1.0
        var cachedFontStyle: SubtitleFontStyle = .avenirNext
        var cachedBackgroundStyle: SubtitleBackgroundStyle = .shadow
    }

    private final class SemaphoreBox: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 3)
    }

    private static let scopeColumns = 128
    private static let scopeRows = 64

    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
    private let mfxPrepPipelineState: MTLRenderPipelineState?
    private let mfxCompositePipelineState: MTLRenderPipelineState?
    private let scopeComputePipelineState: MTLComputePipelineState?
    private var textureCache: CVMetalTextureCache?

    private var swTextureRing: [SoftwareTextureSlot] = Array(repeating: SoftwareTextureSlot(), count: 3)
    private var swRingIndex: Int = 0
    private let swSemaphoreBox = SemaphoreBox()
    private var offscreenSwSlot = SoftwareTextureSlot()
    private var swBGRAScratch: [UInt8] = []
    private var swsContext: UnsafeMutablePointer<SwsContext>?
    private var swsWidth: Int32 = 0
    private var swsHeight: Int32 = 0
    private var swsSrcFormat: AVPixelFormat = AV_PIX_FMT_NONE

    private var primarySubSlot = SubtitleTextureSlot()
    private var secondarySubSlot = SubtitleTextureSlot()

    private var mfxInputTexture: MTLTexture?
    private var mfxOutputTexture: MTLTexture?
    private var mfxInputWidth: Int = 0
    private var mfxInputHeight: Int = 0
    private var mfxOutputWidth: Int = 0
    private var mfxOutputHeight: Int = 0
    private var mfxIsHDR: Bool = false
#if canImport(MetalFX)
    private var spatialScalerObj: AnyObject?
#endif

    private var scopeBinsBuffer: MTLBuffer?
    private var lastScopeCaptureHostTime: CFTimeInterval = 0

    public static var isMetalFXSupported: Bool {
#if canImport(MetalFX)
        guard let dev = MTLCreateSystemDefaultDevice() else { return false }
        return MTLFXSpatialScalerDescriptor.supportsDevice(dev)
#else
        return false
#endif
    }

    public init?(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        guard let dev = device,
              let queue = dev.makeCommandQueue() else {
            return nil
        }
        self.device = dev
        self.commandQueue = queue

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
        self.textureCache = cache

        let bundle = Bundle(for: MetalVideoRenderer.self)
        let library: MTLLibrary
        if let bundleLib = try? dev.makeDefaultLibrary(bundle: bundle) {
            library = bundleLib
        } else if let shaderURL = bundle.url(forResource: "Shaders", withExtension: "msl"),
                  let source = try? String(contentsOf: shaderURL, encoding: .utf8) {
            let options = MTLCompileOptions()
            if #available(macOS 15.0, *) {
                options.mathMode = .fast
            }
            guard let compiled = try? dev.makeLibrary(source: source, options: options) else {
                return nil
            }
            library = compiled
        } else if let mainLib = dev.makeDefaultLibrary() {
            library = mainLib
        } else {
            return nil
        }

        guard let vertexFn = library.makeFunction(name: "videoVertexShader"),
              let fragmentFn = library.makeFunction(name: "videoFragmentShader") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertexFn
        desc.fragmentFunction = fragmentFn
        desc.colorAttachments[0].pixelFormat = .rgba16Float

        do {
            self.pipelineState = try dev.makeRenderPipelineState(descriptor: desc)
        } catch {
            return nil
        }

        if let prepFn = library.makeFunction(name: "videoMetalFXPrepShader") {
            let prepDesc = MTLRenderPipelineDescriptor()
            prepDesc.vertexFunction = vertexFn
            prepDesc.fragmentFunction = prepFn
            prepDesc.colorAttachments[0].pixelFormat = .rgba16Float
            self.mfxPrepPipelineState = try? dev.makeRenderPipelineState(descriptor: prepDesc)
        } else {
            self.mfxPrepPipelineState = nil
        }

        if let compFn = library.makeFunction(name: "videoMetalFXCompositeShader") {
            let compDesc = MTLRenderPipelineDescriptor()
            compDesc.vertexFunction = vertexFn
            compDesc.fragmentFunction = compFn
            compDesc.colorAttachments[0].pixelFormat = .rgba16Float
            self.mfxCompositePipelineState = try? dev.makeRenderPipelineState(descriptor: compDesc)
        } else {
            self.mfxCompositePipelineState = nil
        }

        if let scopeFn = library.makeFunction(name: "computeColorScopesKernel") {
            self.scopeComputePipelineState = try? dev.makeComputePipelineState(function: scopeFn)
        } else {
            self.scopeComputePipelineState = nil
        }

        let scopeByteCount = Self.scopeColumns * Self.scopeRows * 4 * MemoryLayout<UInt32>.stride
        self.scopeBinsBuffer = dev.makeBuffer(length: scopeByteCount, options: .storageModeShared)
    }

    deinit {
        if let sws = swsContext {
            sws_freeContext(sws)
        }
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    public func configureLayer(_ layer: CAMetalLayer) {
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.wantsExtendedDynamicRangeContent = true
        layer.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        layer.framebufferOnly = true
        layer.isOpaque = true
    }

    public func render(
        frame: DecodedVideoFrame?,
        subtitleCue: SubtitleCue?,
        secondarySubtitleCue: SubtitleCue? = nil,
        into drawable: CAMetalDrawable,
        drawableSize: CGSize,
        edrHeadroom: Float,
        scalingMode: VideoScalingMode = .bicubic,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        enhancements: VideoEnhancementSettings = .default,
        cropRect: NormalizedCropRect = .full,
        captureScopes: Bool = false,
        onScopeSnapshot: (@Sendable (ColorScopeSnapshot) -> Void)? = nil,
        onPrimarySubtitleNormalizedRect: (@Sendable (CGRect?) -> Void)? = nil
    ) {
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        var shouldRunScopes = false
        if captureScopes, let onScopeSnapshot {
            let now = CACurrentMediaTime()
            if now - lastScopeCaptureHostTime >= 0.065 {
                lastScopeCaptureHostTime = now
                shouldRunScopes = true
            }
            _ = onScopeSnapshot
        }

        if let frame {
            let primaryRect = encodeVideoPass(
                frame: frame,
                subtitleCue: subtitleCue,
                secondarySubtitleCue: secondarySubtitleCue,
                renderPass: pass,
                targetSize: drawableSize,
                edrHeadroom: edrHeadroom,
                scalingMode: scalingMode,
                aspectRatioMode: aspectRatioMode,
                subtitleScale: subtitleScale,
                subtitleFontStyle: subtitleFontStyle,
                subtitleBackgroundStyle: subtitleBackgroundStyle,
                enhancements: enhancements,
                cropRect: cropRect,
                captureScopes: shouldRunScopes,
                onScopeSnapshot: shouldRunScopes ? onScopeSnapshot : nil,
                isLiveRender: true,
                commandBuffer: commandBuffer
            )
            onPrimarySubtitleNormalizedRect?(primaryRect)
        } else {
            onPrimarySubtitleNormalizedRect?(nil)
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
                encoder.endEncoding()
            }
        }

        commandBuffer.present(drawable)
        commandBuffer.commit()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }
    }

    /// Creates an offscreen rgba16Float render target texture suitable for reuse across frames.
    public func makeOffscreenTargetTexture(
        width: Int,
        height: Int,
        storageMode: MTLStorageMode = .shared
    ) -> MTLTexture? {
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        texDesc.usage = [.renderTarget, .shaderRead]
        texDesc.storageMode = storageMode
        return device.makeTexture(descriptor: texDesc)
    }

    /// Renders a decoded frame into an offscreen rgba16Float MTLTexture (for GPU tests and HDR screenshots).
    public func renderOffscreen(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        secondarySubtitleCue: SubtitleCue? = nil,
        targetSize: CGSize? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        enhancements: VideoEnhancementSettings = .default,
        cropRect: NormalizedCropRect = .full
    ) -> MTLTexture? {
        renderOffscreenWithTimings(
            frame: frame,
            subtitleCue: subtitleCue,
            secondarySubtitleCue: secondarySubtitleCue,
            targetSize: targetSize,
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: aspectRatioMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            enhancements: enhancements,
            cropRect: cropRect
        )?.texture
    }

    /// Renders a decoded frame offscreen, optionally reusing `reusableTexture`, and returns hardware GPU + CPU encode timings.
    public func renderOffscreenWithTimings(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        secondarySubtitleCue: SubtitleCue? = nil,
        targetSize: CGSize? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        enhancements: VideoEnhancementSettings = .default,
        cropRect: NormalizedCropRect = .full,
        into reusableTexture: MTLTexture? = nil
    ) -> (texture: MTLTexture, cpuEncodeMs: Double, gpuMs: Double)? {
        renderOffscreenWithScopes(
            frame: frame,
            subtitleCue: subtitleCue,
            secondarySubtitleCue: secondarySubtitleCue,
            targetSize: targetSize,
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: aspectRatioMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            enhancements: enhancements,
            cropRect: cropRect,
            captureScopes: false,
            into: reusableTexture
        ).map { ($0.texture, $0.cpuEncodeMs, $0.gpuMs) }
    }

    /// Offscreen render returning optional synchronous GPU Luma/RGB scope snapshot alongside timings.
    public func renderOffscreenWithScopes(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        secondarySubtitleCue: SubtitleCue? = nil,
        targetSize: CGSize? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        enhancements: VideoEnhancementSettings = .default,
        cropRect: NormalizedCropRect = .full,
        captureScopes: Bool = true,
        into reusableTexture: MTLTexture? = nil
    ) -> (texture: MTLTexture, scopes: ColorScopeSnapshot?, cpuEncodeMs: Double, gpuMs: Double)? {
        let width = max(1, Int(targetSize?.width ?? CGFloat(frame.width)))
        let height = max(1, Int(targetSize?.height ?? CGFloat(frame.height)))

        let outTexture: MTLTexture
        if let reusable = reusableTexture,
           reusable.width == width,
           reusable.height == height,
           reusable.pixelFormat == .rgba16Float,
           reusable.usage.contains(.renderTarget) {
            outTexture = reusable
        } else if let allocated = makeOffscreenTargetTexture(width: width, height: height, storageMode: .shared) {
            outTexture = allocated
        } else {
            return nil
        }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else {
            return nil
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = outTexture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        final class ScopeCaptureBox: @unchecked Sendable {
            var snapshot: ColorScopeSnapshot?
        }
        let scopeBox = ScopeCaptureBox()
        let scopeHandler: (@Sendable (ColorScopeSnapshot) -> Void)?
        if captureScopes {
            scopeHandler = { @Sendable (snap: ColorScopeSnapshot) in
                scopeBox.snapshot = snap
            }
        } else {
            scopeHandler = nil
        }

        let encodeStart = CACurrentMediaTime()
        _ = encodeVideoPass(
            frame: frame,
            subtitleCue: subtitleCue,
            secondarySubtitleCue: secondarySubtitleCue,
            renderPass: pass,
            targetSize: CGSize(width: width, height: height),
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: aspectRatioMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            enhancements: enhancements,
            cropRect: cropRect,
            captureScopes: captureScopes,
            onScopeSnapshot: scopeHandler,
            isLiveRender: false,
            commandBuffer: commandBuffer
        )

        commandBuffer.commit()
        let encodeEnd = CACurrentMediaTime()
        commandBuffer.waitUntilCompleted()
        if let cache = textureCache {
            CVMetalTextureCacheFlush(cache, 0)
        }

        let cpuEncodeMs = max(0.0, (encodeEnd - encodeStart) * 1000.0)
        let gpuDuration = commandBuffer.gpuEndTime > commandBuffer.gpuStartTime
            ? (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000.0
            : max(0.0, (CACurrentMediaTime() - encodeStart) * 1000.0)
        return (outTexture, scopeBox.snapshot, cpuEncodeMs, gpuDuration)
    }

    /// Renders a decoded frame into an 8-bit Display-P3/sRGB CGImage via Metal offscreen tone mapping.
    public func renderToCGImage(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        secondarySubtitleCue: SubtitleCue? = nil,
        targetSize: CGSize? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        enhancements: VideoEnhancementSettings = .default,
        cropRect: NormalizedCropRect = .full,
        useBT709SRGB: Bool = false
    ) -> CGImage? {
        let resolvedSize = targetSize ?? CGSize(width: frame.width, height: frame.height)
        guard let tex = renderOffscreen(
            frame: frame,
            subtitleCue: subtitleCue,
            secondarySubtitleCue: secondarySubtitleCue,
            targetSize: resolvedSize,
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: aspectRatioMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            enhancements: enhancements,
            cropRect: cropRect
        ) else {
            return nil
        }

        let width = tex.width
        let height = tex.height
        let float16Count = width * height * 4
        var float16Pixels = [Float16](repeating: 0, count: float16Count)
        float16Pixels.withUnsafeMutableBytes { raw in
            tex.getBytes(
                raw.baseAddress!,
                bytesPerRow: width * 4 * MemoryLayout<Float16>.stride,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }

        var rgba8 = [UInt8](repeating: 255, count: float16Count)
        let invGamma: Float = 1.0 / 2.2
        for i in stride(from: 0, to: float16Count, by: 4) {
            for c in 0..<3 {
                let lin = max(0.0, min(1.0, Float(float16Pixels[i + c])))
                let enc = powf(lin, invGamma)
                rgba8[i + c] = UInt8((enc * 255.0).rounded())
            }
            rgba8[i + 3] = 255
        }

        let data = Data(rgba8)
        let colorSpace: CGColorSpace? = useBT709SRGB
            ? CGColorSpace(name: CGColorSpace.sRGB)
            : (CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB))
        guard let provider = CGDataProvider(data: data as CFData),
              let cs = colorSpace else {
            return nil
        }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    /// Renders a decoded frame to a Display-P3 PNG byte buffer via Metal offscreen pass.
    public func renderToPNGData(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        secondarySubtitleCue: SubtitleCue? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        enhancements: VideoEnhancementSettings = .default,
        cropRect: NormalizedCropRect = .full
    ) -> Data? {
        guard let cgImage = renderToCGImage(
            frame: frame,
            subtitleCue: subtitleCue,
            secondarySubtitleCue: secondarySubtitleCue,
            targetSize: CGSize(width: frame.width, height: frame.height),
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: .original,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            enhancements: enhancements,
            cropRect: cropRect,
            useBT709SRGB: false
        ) else {
            return nil
        }

        let outData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(outData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return outData as Data
    }

    private func encodeVideoPass(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue?,
        secondarySubtitleCue: SubtitleCue?,
        renderPass: MTLRenderPassDescriptor,
        targetSize: CGSize,
        edrHeadroom: Float,
        scalingMode: VideoScalingMode,
        aspectRatioMode: VideoAspectRatioMode,
        subtitleScale: Float,
        subtitleFontStyle: SubtitleFontStyle,
        subtitleBackgroundStyle: SubtitleBackgroundStyle,
        enhancements: VideoEnhancementSettings,
        cropRect: NormalizedCropRect,
        captureScopes: Bool,
        onScopeSnapshot: (@Sendable (ColorScopeSnapshot) -> Void)?,
        isLiveRender: Bool,
        commandBuffer: MTLCommandBuffer
    ) -> CGRect? {
        var acquiredSoftwarePermit = false
        if isLiveRender, case .softwareFrame = frame.storage {
            swSemaphoreBox.semaphore.wait()
            acquiredSoftwarePermit = true
        }

        guard let bound = bindTextures(for: frame, isLiveRender: isLiveRender) else {
            if acquiredSoftwarePermit {
                swSemaphoreBox.semaphore.signal()
            }
            if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) {
                encoder.endEncoding()
            }
            return nil
        }

        let effectiveVideoW = max(1.0, CGFloat(frame.width) * CGFloat(cropRect.width))
        let effectiveVideoH = max(1.0, CGFloat(frame.height) * CGFloat(cropRect.height))
        let scale = Self.computeVideoScale(
            videoWidth: effectiveVideoW,
            videoHeight: effectiveVideoH,
            drawableWidth: targetSize.width,
            drawableHeight: targetSize.height,
            aspectRatioMode: aspectRatioMode
        )
        let effectiveScaling = Self.effectiveScalingMode(
            scalingMode,
            videoWidth: Int(effectiveVideoW.rounded()),
            videoHeight: Int(effectiveVideoH.rounded()),
            drawableWidth: targetSize.width,
            drawableHeight: targetSize.height,
            aspectRatioMode: aspectRatioMode
        )

        var hasSub: Int32 = 0
        var subRect = SIMD4<Float>(0, 0, 0, 0)
        var primaryNormalizedRect: CGRect?
        if let subInfo = updateSubtitleTextureIfNeeded(
            slot: &primarySubSlot,
            for: subtitleCue,
            targetWidth: Int(targetSize.width),
            scale: subtitleScale,
            fontStyle: subtitleFontStyle,
            backgroundStyle: subtitleBackgroundStyle
        ) {
            if let bitmap = subtitleCue?.bitmap {
                hasSub = 2
                subRect = SIMD4<Float>(
                    bitmap.normalizedX,
                    bitmap.normalizedY,
                    bitmap.normalizedWidth,
                    bitmap.normalizedHeight
                )
            } else if subInfo.size.width > 0, subInfo.size.height > 0 {
                hasSub = 1
                let normW = Float(subInfo.size.width / targetSize.width)
                let normH = Float(subInfo.size.height / targetSize.height)
                let normX: Float
                let normY: Float
                if let pos = subtitleCue?.assNormalizedPos {
                    normX = max(0.02, min(1.0 - normW - 0.02, pos.x - normW * 0.5))
                    normY = max(0.02, min(1.0 - normH - 0.02, pos.y - normH * 0.5))
                } else {
                    (normX, normY) = Self.assAlignedSubtitleOrigin(
                        normWidth: normW,
                        normHeight: normH,
                        assAlignment: subtitleCue?.assAlignment
                    )
                }
                subRect = SIMD4<Float>(normX, normY, normW, normH)
                primaryNormalizedRect = CGRect(
                    x: CGFloat(normX),
                    y: CGFloat(normY),
                    width: CGFloat(normW),
                    height: CGFloat(normH)
                )
            }
        }

        var hasSecondary: Int32 = 0
        var secondaryRect = SIMD4<Float>(0, 0, 0, 0)
        if let secInfo = updateSubtitleTextureIfNeeded(
            slot: &secondarySubSlot,
            for: secondarySubtitleCue,
            targetWidth: Int(targetSize.width),
            scale: subtitleScale * 0.86,
            fontStyle: subtitleFontStyle,
            backgroundStyle: subtitleBackgroundStyle
        ), secInfo.size.width > 0, secInfo.size.height > 0 {
            hasSecondary = 1
            let normW = Float(secInfo.size.width / targetSize.width)
            let normH = Float(secInfo.size.height / targetSize.height)
            let normX = (1.0 - normW) * 0.5
            let normY: Float
            if hasSub == 1 {
                normY = max(0.03, subRect.y - normH - 0.015)
            } else {
                normY = 0.055
            }
            secondaryRect = SIMD4<Float>(normX, normY, normW, normH)
        }

        let contentPeak: Float
        if let dovi = frame.colorInfo.dovi, dovi.targetMaxNits > 1 {
            contentPeak = dovi.targetMaxNits
        } else if frame.colorInfo.maxCLL > 0 {
            contentPeak = Float(frame.colorInfo.maxCLL)
        } else {
            contentPeak = frame.colorInfo.masteringMaxLuminance
        }

        let (doviMode, doviTuple) = DoViFrameUniforms.build(from: frame.colorInfo)
        var doviUniforms = doviTuple

        var resolvedScaling = effectiveScaling
        var didEncodeMetalFX = false
        var uniforms = VideoRenderUniforms(
            videoScale: scale,
            planeMode: bound.planeMode,
            colorRange: frame.colorInfo.range.rawValue,
            colorMatrix: frame.colorInfo.matrix.rawValue,
            transfer: frame.colorInfo.transfer.rawValue,
            isWideGamutBT2020: frame.colorInfo.isWideGamutBT2020 ? 1 : 0,
            scalingMode: resolvedScaling.rawValue,
            bitScale: bound.bitScale,
            edrHeadroom: max(1.0, edrHeadroom),
            masteringMaxNits: max(100.0, contentPeak),
            hasSubtitle: hasSub,
            subtitleRect: subRect,
            cropRect: SIMD4<Float>(cropRect.x, cropRect.y, cropRect.width, cropRect.height),
            enhancementParams: SIMD4<Float>(
                enhancements.debandStrength,
                enhancements.casSharpness,
                enhancements.animeRestoreStrength,
                edrHeadroom > 1.05 ? 1.4 : 1.0
            ),
            hasSecondarySub: hasSecondary,
            doviMode: doviMode,
            scopeCols: Int32(Self.scopeColumns),
            scopeRows: Int32(Self.scopeRows),
            secondarySubRect: secondaryRect
        )

        if effectiveScaling == .metalFX {
            let scaledOutW = max(1, Int((targetSize.width * CGFloat(scale.x)).rounded()))
            let scaledOutH = max(1, Int((targetSize.height * CGFloat(scale.y)).rounded()))
            let inW = max(1, Int(effectiveVideoW.rounded()))
            let inH = max(1, Int(effectiveVideoH.rounded()))
            didEncodeMetalFX = encodeMetalFXPipelineIfAvailable(
                inW: inW,
                inH: inH,
                outW: scaledOutW,
                outH: scaledOutH,
                isHDR: frame.colorInfo.isHDR,
                uniforms: &uniforms,
                doviUniforms: &doviUniforms,
                bound: bound,
                renderPass: renderPass,
                commandBuffer: commandBuffer
            )
            if !didEncodeMetalFX {
                resolvedScaling = .lanczos3
                uniforms.scalingMode = resolvedScaling.rawValue
            }
        }

        if !didEncodeMetalFX {
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
                if acquiredSoftwarePermit {
                    swSemaphoreBox.semaphore.signal()
                }
                return nil
            }
            precondition(MemoryLayout<VideoRenderUniforms>.size == MemoryLayout<VideoRenderUniforms>.stride)
            precondition(MemoryLayout<DoViFrameUniforms>.size == MemoryLayout<DoViFrameUniforms>.stride)
            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
            encoder.setFragmentBytes(&doviUniforms, length: MemoryLayout<DoViFrameUniforms>.size, index: 1)
            encoder.setFragmentTexture(bound.tex0, index: 0)
            encoder.setFragmentTexture(bound.tex1 ?? bound.tex0, index: 1)
            encoder.setFragmentTexture(bound.tex2 ?? bound.tex0, index: 2)
            encoder.setFragmentTexture(primarySubSlot.texture ?? bound.tex0, index: 3)
            encoder.setFragmentTexture(secondarySubSlot.texture ?? bound.tex0, index: 4)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        }

        var dispatchedScopes = false
        if captureScopes,
           let scopePipe = scopeComputePipelineState,
           let binsBuffer = scopeBinsBuffer,
           let blit = commandBuffer.makeBlitCommandEncoder() {
            blit.fill(buffer: binsBuffer, range: 0..<binsBuffer.length, value: 0)
            blit.endEncoding()
            if let compute = commandBuffer.makeComputeCommandEncoder() {
                compute.setComputePipelineState(scopePipe)
                compute.setBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
                compute.setBytes(&doviUniforms, length: MemoryLayout<DoViFrameUniforms>.size, index: 1)
                compute.setBuffer(binsBuffer, offset: 0, index: 2)
                compute.setTexture(bound.tex0, index: 0)
                compute.setTexture(bound.tex1 ?? bound.tex0, index: 1)
                compute.setTexture(bound.tex2 ?? bound.tex0, index: 2)
                let threads = MTLSize(width: 256, height: 128, depth: 1)
                let tg = MTLSize(width: 16, height: 8, depth: 1)
                compute.dispatchThreads(threads, threadsPerThreadgroup: tg)
                compute.endEncoding()
                dispatchedScopes = true
            }
        }

        let retainedRefs = UncheckedCVTextureRefs(bound.cvRefs)
        let retainedFrame = frame
        let permitBox = acquiredSoftwarePermit ? swSemaphoreBox : nil
        let binsBox = dispatchedScopes ? UncheckedBufferBox(buffer: scopeBinsBuffer, callback: onScopeSnapshot) : nil
        commandBuffer.addCompletedHandler { _ in
            permitBox?.semaphore.signal()
            if let binsBox, let snap = binsBox.decodeSnapshot(cols: Self.scopeColumns, rows: Self.scopeRows) {
                binsBox.callback?(snap)
            }
            _ = (retainedRefs, retainedFrame)
        }

        return primaryNormalizedRect
    }

    private struct UncheckedBufferBox: @unchecked Sendable {
        let buffer: MTLBuffer?
        let callback: (@Sendable (ColorScopeSnapshot) -> Void)?

        func decodeSnapshot(cols: Int, rows: Int) -> ColorScopeSnapshot? {
            guard let buffer else { return nil }
            let planeStride = cols * rows
            let total = planeStride * 4
            guard buffer.length >= total * MemoryLayout<UInt32>.stride else { return nil }
            let ptr = buffer.contents().assumingMemoryBound(to: UInt32.self)

            func normalizePlane(offset: Int) -> [UInt8] {
                var peak: UInt32 = 1
                for i in 0..<planeStride {
                    peak = max(peak, ptr[offset + i])
                }
                let inv = 255.0 / Float(min(peak, 24))
                var out = [UInt8](repeating: 0, count: planeStride)
                for i in 0..<planeStride {
                    let v = ptr[offset + i]
                    if v > 0 {
                        out[i] = UInt8(min(255, max(32, Int((Float(v) * inv).rounded()))))
                    }
                }
                return out
            }

            return ColorScopeSnapshot(
                columns: cols,
                rows: rows,
                lumaWaveform: normalizePlane(offset: 0),
                redParade: normalizePlane(offset: planeStride),
                greenParade: normalizePlane(offset: planeStride * 2),
                blueParade: normalizePlane(offset: planeStride * 3)
            )
        }
    }

    private func encodeMetalFXPipelineIfAvailable(
        inW: Int,
        inH: Int,
        outW: Int,
        outH: Int,
        isHDR: Bool,
        uniforms: inout VideoRenderUniforms,
        doviUniforms: inout DoViFrameUniforms,
        bound: BoundPlaneTextures,
        renderPass: MTLRenderPassDescriptor,
        commandBuffer: MTLCommandBuffer
    ) -> Bool {
#if canImport(MetalFX)
        guard let prepPipe = mfxPrepPipelineState,
              let compPipe = mfxCompositePipelineState,
              inW >= 32, inH >= 32,
              outW >= inW, outH >= inH,
              MTLFXSpatialScalerDescriptor.supportsDevice(device) else {
            return false
        }

        let needNewScaler = (
            spatialScalerObj == nil ||
            mfxInputWidth != inW ||
            mfxInputHeight != inH ||
            mfxOutputWidth != outW ||
            mfxOutputHeight != outH ||
            mfxIsHDR != isHDR
        )

        if needNewScaler {
            let desc = MTLFXSpatialScalerDescriptor()
            desc.inputWidth = inW
            desc.inputHeight = inH
            desc.outputWidth = outW
            desc.outputHeight = outH
            desc.colorTextureFormat = .rgba16Float
            desc.outputTextureFormat = .rgba16Float
            desc.colorProcessingMode = isHDR ? .hdr : .linear
            guard let scaler = desc.makeSpatialScaler(device: device) else {
                return false
            }

            let inDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: inW,
                height: inH,
                mipmapped: false
            )
            inDesc.usage = scaler.colorTextureUsage.union([.renderTarget, .shaderRead])
            inDesc.storageMode = .private

            let outDesc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba16Float,
                width: outW,
                height: outH,
                mipmapped: false
            )
            outDesc.usage = scaler.outputTextureUsage.union([.renderTarget, .shaderRead, .shaderWrite])
            outDesc.storageMode = .private

            guard let inTex = device.makeTexture(descriptor: inDesc),
                  let outTex = device.makeTexture(descriptor: outDesc) else {
                return false
            }

            mfxInputTexture = inTex
            mfxOutputTexture = outTex
            mfxInputWidth = inW
            mfxInputHeight = inH
            mfxOutputWidth = outW
            mfxOutputHeight = outH
            mfxIsHDR = isHDR
            spatialScalerObj = scaler
        }

        guard let scaler = spatialScalerObj as? MTLFXSpatialScaler,
              let inTex = mfxInputTexture,
              let outTex = mfxOutputTexture else {
            return false
        }

        // Pass 1: Color/HDR/Deband/Anime -> private rgba16Float source texture
        let prepPass = MTLRenderPassDescriptor()
        prepPass.colorAttachments[0].texture = inTex
        prepPass.colorAttachments[0].loadAction = .dontCare
        prepPass.colorAttachments[0].storeAction = .store
        guard let prepEnc = commandBuffer.makeRenderCommandEncoder(descriptor: prepPass) else {
            return false
        }
        prepEnc.setRenderPipelineState(prepPipe)
        prepEnc.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
        prepEnc.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
        prepEnc.setFragmentBytes(&doviUniforms, length: MemoryLayout<DoViFrameUniforms>.size, index: 1)
        prepEnc.setFragmentTexture(bound.tex0, index: 0)
        prepEnc.setFragmentTexture(bound.tex1 ?? bound.tex0, index: 1)
        prepEnc.setFragmentTexture(bound.tex2 ?? bound.tex0, index: 2)
        prepEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        prepEnc.endEncoding()

        // Pass 2: MetalFX AI Spatial Upscale
        scaler.colorTexture = inTex
        scaler.inputContentWidth = inW
        scaler.inputContentHeight = inH
        scaler.outputTexture = outTex
        scaler.encode(commandBuffer: commandBuffer)

        // Pass 3: Composite upscaled video + crisp Retina subtitles + post-CAS onto target drawable
        guard let compEnc = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            return false
        }
        compEnc.setRenderPipelineState(compPipe)
        compEnc.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
        compEnc.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
        compEnc.setFragmentTexture(outTex, index: 0)
        compEnc.setFragmentTexture(primarySubSlot.texture ?? outTex, index: 3)
        compEnc.setFragmentTexture(secondarySubSlot.texture ?? outTex, index: 4)
        compEnc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        compEnc.endEncoding()
        return true
#else
        return false
#endif
    }

    private struct UncheckedCVTextureRefs: @unchecked Sendable {
        let refs: [CVMetalTexture]
        init(_ refs: [CVMetalTexture]) {
            self.refs = refs
        }
    }

    private struct BoundPlaneTextures {
        let tex0: MTLTexture
        let tex1: MTLTexture?
        let tex2: MTLTexture?
        let planeMode: Int32
        let bitScale: Float
        var cvRefs: [CVMetalTexture] = []
    }

    private func bindTextures(for frame: DecodedVideoFrame, isLiveRender: Bool) -> BoundPlaneTextures? {
        switch frame.storage {
        case .pixelBuffer(let box):
            return bindCVPixelBuffer(box.buffer)
        case .softwareFrame(let frameBox):
            if isLiveRender {
                let slotIdx = swRingIndex
                swRingIndex = (swRingIndex + 1) % swTextureRing.count
                return uploadSoftwareFrame(frameBox.pointer, into: &swTextureRing[slotIdx])
            }
            return uploadSoftwareFrame(frameBox.pointer, into: &offscreenSwSlot)
        }
    }

    private func bindCVPixelBuffer(_ pixelBuffer: CVPixelBuffer) -> BoundPlaneTextures? {
        guard let cache = textureCache else { return nil }
        let pixFmt = CVPixelBufferGetPixelFormatType(pixelBuffer)

        if pixFmt == kCVPixelFormatType_32BGRA {
            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            guard let (cvTex, mtlTex) = makeCVMetalTexture(
                cache: cache,
                pixelBuffer: pixelBuffer,
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                planeIndex: 0
            ) else { return nil }
            return BoundPlaneTextures(tex0: mtlTex, tex1: nil, tex2: nil, planeMode: 2, bitScale: 1.0, cvRefs: [cvTex])
        }

        let is10Bit = (pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                       pixFmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
        let yFmt: MTLPixelFormat = is10Bit ? .r16Unorm : .r8Unorm
        let uvFmt: MTLPixelFormat = is10Bit ? .rg16Unorm : .rg8Unorm

        let yW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let uvW = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvH = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        guard let (cvY, mtlY) = makeCVMetalTexture(
            cache: cache,
            pixelBuffer: pixelBuffer,
            pixelFormat: yFmt,
            width: yW,
            height: yH,
            planeIndex: 0
        ),
              let (cvUV, mtlUV) = makeCVMetalTexture(
            cache: cache,
            pixelBuffer: pixelBuffer,
            pixelFormat: uvFmt,
            width: uvW,
            height: uvH,
            planeIndex: 1
        ) else {
            return nil
        }

        return BoundPlaneTextures(
            tex0: mtlY,
            tex1: mtlUV,
            tex2: nil,
            planeMode: 0,
            bitScale: 1.0,
            cvRefs: [cvY, cvUV]
        )
    }

    private func makeCVMetalTexture(
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        pixelFormat: MTLPixelFormat,
        width: Int,
        height: Int,
        planeIndex: Int
    ) -> (CVMetalTexture, MTLTexture)? {
        var cvTexOut: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault,
            cache,
            pixelBuffer,
            nil,
            pixelFormat,
            width,
            height,
            planeIndex,
            &cvTexOut
        )
        guard status == kCVReturnSuccess,
              let cvTex = cvTexOut,
              let mtlTex = CVMetalTextureGetTexture(cvTex) else {
            return nil
        }
        return (cvTex, mtlTex)
    }

    private func uploadSoftwareFrame(
        _ frame: UnsafeMutablePointer<AVFrame>,
        into slot: inout SoftwareTextureSlot
    ) -> BoundPlaneTextures? {
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        guard width > 0, height > 0 else { return nil }

        let fmt = AVPixelFormat(rawValue: frame.pointee.format)

        if fmt == AV_PIX_FMT_NV12 || fmt == AV_PIX_FMT_P010LE {
            let isP010 = (fmt == AV_PIX_FMT_P010LE)
            let yFmt: MTLPixelFormat = isP010 ? .r16Unorm : .r8Unorm
            let uvFmt: MTLPixelFormat = isP010 ? .rg16Unorm : .rg8Unorm
            let chromaW = max(1, (width + 1) / 2)
            let chromaH = max(1, (height + 1) / 2)
            let yTex = ensureTexture(&slot.y, width: width, height: height, format: yFmt)
            let uvTex = ensureTexture(&slot.u, width: chromaW, height: chromaH, format: uvFmt)

            if let yTex, let uvTex, let yPtr = frame.pointee.data.0, let uvPtr = frame.pointee.data.1 {
                yTex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: yPtr,
                    bytesPerRow: Int(frame.pointee.linesize.0)
                )
                uvTex.replace(
                    region: MTLRegionMake2D(0, 0, chromaW, chromaH),
                    mipmapLevel: 0,
                    withBytes: uvPtr,
                    bytesPerRow: Int(frame.pointee.linesize.1)
                )
                return BoundPlaneTextures(tex0: yTex, tex1: uvTex, tex2: nil, planeMode: 0, bitScale: 1.0)
            }
        }

        if let desc = av_pix_fmt_desc_get(fmt),
           desc.pointee.nb_components >= 3,
           (Int32(desc.pointee.flags) & AV_PIX_FMT_FLAG_PLANAR) != 0,
           (Int32(desc.pointee.flags) & AV_PIX_FMT_FLAG_RGB) == 0 {
            let depth = Int(desc.pointee.comp.0.depth)
            let is16 = depth > 8
            let planeFormat: MTLPixelFormat = is16 ? .r16Unorm : .r8Unorm
            let log2W = Int(desc.pointee.log2_chroma_w)
            let log2H = Int(desc.pointee.log2_chroma_h)
            let chromaW = max(1, (width + (1 << log2W) - 1) >> log2W)
            let chromaH = max(1, (height + (1 << log2H) - 1) >> log2H)

            if let yTex = ensureTexture(&slot.y, width: width, height: height, format: planeFormat),
               let uTex = ensureTexture(&slot.u, width: chromaW, height: chromaH, format: planeFormat),
               let vTex = ensureTexture(&slot.v, width: chromaW, height: chromaH, format: planeFormat),
               let yData = frame.pointee.data.0,
               let uData = frame.pointee.data.1,
               let vData = frame.pointee.data.2 {
                yTex.replace(
                    region: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0,
                    withBytes: yData,
                    bytesPerRow: Int(frame.pointee.linesize.0)
                )
                uTex.replace(
                    region: MTLRegionMake2D(0, 0, chromaW, chromaH),
                    mipmapLevel: 0,
                    withBytes: uData,
                    bytesPerRow: Int(frame.pointee.linesize.1)
                )
                vTex.replace(
                    region: MTLRegionMake2D(0, 0, chromaW, chromaH),
                    mipmapLevel: 0,
                    withBytes: vData,
                    bytesPerRow: Int(frame.pointee.linesize.2)
                )

                let bitScale: Float
                switch depth {
                case 10: bitScale = 65535.0 / 1023.0
                case 12: bitScale = 65535.0 / 4095.0
                default: bitScale = 1.0
                }
                return BoundPlaneTextures(tex0: yTex, tex1: uTex, tex2: vTex, planeMode: 1, bitScale: bitScale)
            }
        }

        // Universal swscale BGRA fallback for exotic pixel formats
        let srcW = frame.pointee.width
        let srcH = frame.pointee.height
        if swsContext == nil || swsWidth != srcW || swsHeight != srcH || swsSrcFormat != fmt {
            swsContext = sws_getCachedContext(
                swsContext,
                srcW, srcH, fmt,
                srcW, srcH, AV_PIX_FMT_BGRA,
                Int32(SWS_BILINEAR.rawValue), nil, nil, nil
            )
            swsWidth = srcW
            swsHeight = srcH
            swsSrcFormat = fmt
        }

        guard let sws = swsContext,
              let bgraTex = ensureTexture(&slot.y, width: width, height: height, format: .bgra8Unorm) else {
            return nil
        }

        let bytesPerRow = width * 4
        if swBGRAScratch.count < bytesPerRow * height {
            swBGRAScratch = [UInt8](repeating: 0, count: bytesPerRow * height)
        }

        swBGRAScratch.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            _ = ff_sws_scale_frame_to_bgra(sws, frame, base, Int32(bytesPerRow))

            bgraTex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow
            )
        }

        return BoundPlaneTextures(tex0: bgraTex, tex1: nil, tex2: nil, planeMode: 2, bitScale: 1.0)
    }

    private func ensureTexture(
        _ slot: inout MTLTexture?,
        width: Int,
        height: Int,
        format: MTLPixelFormat
    ) -> MTLTexture? {
        if let existing = slot,
           existing.width == width,
           existing.height == height,
           existing.pixelFormat == format {
            return existing
        }
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: format,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        slot = device.makeTexture(descriptor: desc)
        return slot
    }

    private func updateSubtitleTextureIfNeeded(
        slot: inout SubtitleTextureSlot,
        for cue: SubtitleCue?,
        targetWidth: Int,
        scale: Float,
        fontStyle: SubtitleFontStyle,
        backgroundStyle: SubtitleBackgroundStyle
    ) -> (texture: MTLTexture, size: CGSize)? {
        guard let cue else {
            slot.cachedCueID = nil
            slot.cachedText = ""
            slot.cachedSize = .zero
            return nil
        }

        if let bitmap = cue.bitmap {
            if slot.cachedCueID == cue.id, let tex = slot.texture {
                return (tex, slot.cachedSize)
            }
            guard let tex = ensureTexture(&slot.texture, width: bitmap.width, height: bitmap.height, format: .rgba8Unorm) else {
                return nil
            }
            bitmap.rgbaBytes.withUnsafeBytes { raw in
                if let base = raw.baseAddress {
                    tex.replace(
                        region: MTLRegionMake2D(0, 0, bitmap.width, bitmap.height),
                        mipmapLevel: 0,
                        withBytes: base,
                        bytesPerRow: bitmap.width * 4
                    )
                }
            }
            slot.cachedCueID = cue.id
            slot.cachedText = cue.text
            slot.cachedWidth = targetWidth
            slot.cachedSize = CGSize(width: bitmap.width, height: bitmap.height)
            return (tex, slot.cachedSize)
        }

        let clampedWidth = max(320, min(2800, targetWidth))
        if slot.cachedCueID == cue.id,
           slot.cachedText == cue.text,
           abs(slot.cachedWidth - clampedWidth) < 40,
           abs(slot.cachedScale - scale) < 0.01,
           slot.cachedFontStyle == fontStyle,
           slot.cachedBackgroundStyle == backgroundStyle,
           let tex = slot.texture {
            return (tex, slot.cachedSize)
        }

        let fontSize = max(18.0, min(64.0, CGFloat(clampedWidth) * 0.026 * CGFloat(scale)))
        guard let bmp = SubtitleRasterizer.render(
            cue: cue,
            maxWidth: Int(CGFloat(clampedWidth) * 0.85),
            fontSize: fontSize,
            fontStyle: fontStyle,
            backgroundStyle: backgroundStyle
        ) else {
            return nil
        }

        guard let tex = ensureTexture(&slot.texture, width: bmp.width, height: bmp.height, format: .rgba8Unorm) else {
            return nil
        }

        bmp.rgbaBytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                tex.replace(
                    region: MTLRegionMake2D(0, 0, bmp.width, bmp.height),
                    mipmapLevel: 0,
                    withBytes: base,
                    bytesPerRow: bmp.width * 4
                )
            }
        }

        slot.cachedCueID = cue.id
        slot.cachedText = cue.text
        slot.cachedWidth = clampedWidth
        slot.cachedScale = scale
        slot.cachedFontStyle = fontStyle
        slot.cachedBackgroundStyle = backgroundStyle
        slot.cachedSize = CGSize(width: bmp.width, height: bmp.height)
        return (tex, slot.cachedSize)
    }

    /// Bypasses multi-tap upscaling shaders when neither axis actually upscales above native source resolution.
    public static func effectiveScalingMode(
        _ requested: VideoScalingMode,
        videoWidth: Int,
        videoHeight: Int,
        drawableWidth: CGFloat,
        drawableHeight: CGFloat,
        aspectRatioMode: VideoAspectRatioMode
    ) -> VideoScalingMode {
        guard videoWidth > 0, videoHeight > 0, drawableWidth > 0, drawableHeight > 0 else {
            return requested
        }
        let scale = computeVideoScale(
            videoWidth: CGFloat(videoWidth),
            videoHeight: CGFloat(videoHeight),
            drawableWidth: drawableWidth,
            drawableHeight: drawableHeight,
            aspectRatioMode: aspectRatioMode
        )
        let renderedW = drawableWidth * CGFloat(scale.x)
        let renderedH = drawableHeight * CGFloat(scale.y)
        if renderedW <= CGFloat(videoWidth) + 0.5 && renderedH <= CGFloat(videoHeight) + 0.5 {
            return .bilinear
        }
        return requested
    }

    public static func computeVideoScale(
        videoWidth: CGFloat,
        videoHeight: CGFloat,
        drawableWidth: CGFloat,
        drawableHeight: CGFloat,
        aspectRatioMode: VideoAspectRatioMode
    ) -> SIMD2<Float> {
        guard videoWidth > 0, videoHeight > 0, drawableWidth > 0, drawableHeight > 0 else {
            return SIMD2<Float>(1, 1)
        }
        let sourceAspect = videoWidth / videoHeight
        let viewAspect = drawableWidth / drawableHeight

        let targetAspect = aspectRatioMode.fixedAspectRatio.map { CGFloat($0) } ?? sourceAspect
        switch aspectRatioMode {
        case .stretch:
            return SIMD2<Float>(1.0, 1.0)
        case .fill:
            return sourceAspect > viewAspect
                ? SIMD2<Float>(Float(sourceAspect / viewAspect), 1.0)
                : SIMD2<Float>(1.0, Float(viewAspect / sourceAspect))
        case .original, .ratio16x9, .ratio16x10, .ratio21x9, .ratio4x3, .ratio1x1:
            return targetAspect > viewAspect
                ? SIMD2<Float>(1.0, Float(viewAspect / targetAspect))
                : SIMD2<Float>(Float(targetAspect / viewAspect), 1.0)
        }
    }

    /// Computes normalized top-left viewport origin `(x, y)` in `[0, 1]` coordinates
    /// for all 9 ASS `\an1..9` numpad alignments (`1,4,7` left, `2,5,8` center, `3,6,9` right).
    public static func assAlignedSubtitleOrigin(
        normWidth: Float,
        normHeight: Float,
        assAlignment: Int?
    ) -> (x: Float, y: Float) {
        let clampedW = max(0, min(1.0, normWidth))
        let clampedH = max(0, min(1.0, normHeight))
        let align = assAlignment.flatMap { (1...9).contains($0) ? $0 : nil } ?? 2
        let col = (align - 1) % 3
        let normX: Float
        switch col {
        case 0:
            normX = max(0.02, min(1.0 - clampedW - 0.02, 0.045))
        case 2:
            normX = max(0.02, 1.0 - clampedW - 0.045)
        default:
            normX = max(0, (1.0 - clampedW) * 0.5)
        }
        let normY: Float
        switch align {
        case 7...9:
            normY = 0.055
        case 4...6:
            normY = max(0.05, (1.0 - clampedH) * 0.5)
        default:
            normY = max(0.05, 1.0 - clampedH - 0.065)
        }
        return (normX, normY)
    }
}
