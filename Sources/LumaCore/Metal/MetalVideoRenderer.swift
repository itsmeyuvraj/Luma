import CFFmpeg
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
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
    var subtitleNitsScale: Float
    var _pad0: Float = 0
    var _pad1: Float = 0
    var _pad2: Float = 0
}

public final class MetalVideoRenderer: @unchecked Sendable {
    private struct SoftwareTextureSlot {
        var y: MTLTexture?
        var u: MTLTexture?
        var v: MTLTexture?
    }

    private final class SemaphoreBox: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 3)
    }

    public let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let pipelineState: MTLRenderPipelineState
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

    private var subtitleTexture: MTLTexture?
    private var cachedSubtitleCueID: UUID?
    private var cachedSubtitleWidth: Int = 0
    private var cachedSubtitleSize: CGSize = .zero
    private var cachedSubtitleScale: Float = 1.0
    private var cachedSubtitleFontStyle: SubtitleFontStyle = .avenirNext
    private var cachedSubtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow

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
        into drawable: CAMetalDrawable,
        drawableSize: CGSize,
        edrHeadroom: Float,
        scalingMode: VideoScalingMode = .bicubic,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow
    ) {
        guard drawableSize.width > 0, drawableSize.height > 0 else { return }

        guard let commandBuffer = commandQueue.makeCommandBuffer() else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        if let frame {
            encodeVideoPass(
                frame: frame,
                subtitleCue: subtitleCue,
                renderPass: pass,
                targetSize: drawableSize,
                edrHeadroom: edrHeadroom,
                scalingMode: scalingMode,
                aspectRatioMode: aspectRatioMode,
                subtitleScale: subtitleScale,
                subtitleFontStyle: subtitleFontStyle,
                subtitleBackgroundStyle: subtitleBackgroundStyle,
                isLiveRender: true,
                commandBuffer: commandBuffer
            )
        } else if let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
            encoder.endEncoding()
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
        targetSize: CGSize? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow
    ) -> MTLTexture? {
        renderOffscreenWithTimings(
            frame: frame,
            subtitleCue: subtitleCue,
            targetSize: targetSize,
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: aspectRatioMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle
        )?.texture
    }

    /// Renders a decoded frame offscreen, optionally reusing `reusableTexture`, and returns hardware GPU + CPU encode timings.
    public func renderOffscreenWithTimings(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        targetSize: CGSize? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        aspectRatioMode: VideoAspectRatioMode = .original,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow,
        into reusableTexture: MTLTexture? = nil
    ) -> (texture: MTLTexture, cpuEncodeMs: Double, gpuMs: Double)? {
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

        let encodeStart = CACurrentMediaTime()
        encodeVideoPass(
            frame: frame,
            subtitleCue: subtitleCue,
            renderPass: pass,
            targetSize: CGSize(width: width, height: height),
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            aspectRatioMode: aspectRatioMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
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
        return (outTexture, cpuEncodeMs, gpuDuration)
    }

    /// Renders a decoded frame to a Display-P3 PNG byte buffer via Metal offscreen pass.
    public func renderToPNGData(
        frame: DecodedVideoFrame,
        subtitleCue: SubtitleCue? = nil,
        edrHeadroom: Float = 1.0,
        scalingMode: VideoScalingMode = .lanczos3,
        subtitleScale: Float = 1.0,
        subtitleFontStyle: SubtitleFontStyle = .avenirNext,
        subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow
    ) -> Data? {
        guard let tex = renderOffscreen(
            frame: frame,
            subtitleCue: subtitleCue,
            targetSize: CGSize(width: frame.width, height: frame.height),
            edrHeadroom: edrHeadroom,
            scalingMode: scalingMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle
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
        guard let provider = CGDataProvider(data: data as CFData),
              let p3Space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB),
              let cgImage = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: p3Space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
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
        renderPass: MTLRenderPassDescriptor,
        targetSize: CGSize,
        edrHeadroom: Float,
        scalingMode: VideoScalingMode,
        aspectRatioMode: VideoAspectRatioMode,
        subtitleScale: Float,
        subtitleFontStyle: SubtitleFontStyle,
        subtitleBackgroundStyle: SubtitleBackgroundStyle,
        isLiveRender: Bool,
        commandBuffer: MTLCommandBuffer
    ) {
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
            return
        }

        let scale = Self.computeVideoScale(
            videoWidth: CGFloat(frame.width),
            videoHeight: CGFloat(frame.height),
            drawableWidth: targetSize.width,
            drawableHeight: targetSize.height,
            aspectRatioMode: aspectRatioMode
        )
        let effectiveScaling = Self.effectiveScalingMode(
            scalingMode,
            videoWidth: frame.width,
            videoHeight: frame.height,
            drawableWidth: targetSize.width,
            drawableHeight: targetSize.height,
            aspectRatioMode: aspectRatioMode
        )

        var hasSub: Int32 = 0
        var subRect = SIMD4<Float>(0, 0, 0, 0)
        if let subInfo = updateSubtitleTextureIfNeeded(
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
                let normX = (1.0 - normW) * 0.5
                let normY = max(0.05, 1.0 - normH - 0.065)
                subRect = SIMD4<Float>(normX, normY, normW, normH)
            }
        }

        let contentPeak = frame.colorInfo.maxCLL > 0
            ? Float(frame.colorInfo.maxCLL)
            : frame.colorInfo.masteringMaxLuminance

        var uniforms = VideoRenderUniforms(
            videoScale: scale,
            planeMode: bound.planeMode,
            colorRange: frame.colorInfo.range.rawValue,
            colorMatrix: frame.colorInfo.matrix.rawValue,
            transfer: frame.colorInfo.transfer.rawValue,
            isWideGamutBT2020: frame.colorInfo.isWideGamutBT2020 ? 1 : 0,
            scalingMode: effectiveScaling.rawValue,
            bitScale: bound.bitScale,
            edrHeadroom: max(1.0, edrHeadroom),
            masteringMaxNits: max(100.0, contentPeak),
            hasSubtitle: hasSub,
            subtitleRect: subRect,
            subtitleNitsScale: edrHeadroom > 1.05 ? 1.4 : 1.0
        )

        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: renderPass) else {
            if acquiredSoftwarePermit {
                swSemaphoreBox.semaphore.signal()
            }
            return
        }
        precondition(MemoryLayout<VideoRenderUniforms>.size == MemoryLayout<VideoRenderUniforms>.stride)
        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<VideoRenderUniforms>.size, index: 0)
        encoder.setFragmentTexture(bound.tex0, index: 0)
        encoder.setFragmentTexture(bound.tex1 ?? bound.tex0, index: 1)
        encoder.setFragmentTexture(bound.tex2 ?? bound.tex0, index: 2)
        encoder.setFragmentTexture(subtitleTexture ?? bound.tex0, index: 3)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let retainedRefs = UncheckedCVTextureRefs(bound.cvRefs)
        let retainedFrame = frame
        let permitBox = acquiredSoftwarePermit ? swSemaphoreBox : nil
        commandBuffer.addCompletedHandler { _ in
            permitBox?.semaphore.signal()
            _ = (retainedRefs, retainedFrame)
        }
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
        for cue: SubtitleCue?,
        targetWidth: Int,
        scale: Float,
        fontStyle: SubtitleFontStyle,
        backgroundStyle: SubtitleBackgroundStyle
    ) -> (texture: MTLTexture, size: CGSize)? {
        guard let cue else {
            cachedSubtitleCueID = nil
            cachedSubtitleSize = .zero
            return nil
        }

        if let bitmap = cue.bitmap {
            if cachedSubtitleCueID == cue.id, let tex = subtitleTexture {
                return (tex, cachedSubtitleSize)
            }
            var slot = subtitleTexture
            guard let tex = ensureTexture(&slot, width: bitmap.width, height: bitmap.height, format: .rgba8Unorm) else {
                return nil
            }
            subtitleTexture = tex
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
            cachedSubtitleCueID = cue.id
            cachedSubtitleWidth = targetWidth
            cachedSubtitleSize = CGSize(width: bitmap.width, height: bitmap.height)
            return (tex, cachedSubtitleSize)
        }

        let clampedWidth = max(320, min(2800, targetWidth))
        if cachedSubtitleCueID == cue.id,
           abs(cachedSubtitleWidth - clampedWidth) < 40,
           abs(cachedSubtitleScale - scale) < 0.01,
           cachedSubtitleFontStyle == fontStyle,
           cachedSubtitleBackgroundStyle == backgroundStyle,
           let tex = subtitleTexture {
            return (tex, cachedSubtitleSize)
        }

        let fontSize = max(18.0, min(64.0, CGFloat(clampedWidth) * 0.026 * CGFloat(scale)))
        guard let bmp = SubtitleRasterizer.render(
            text: cue.text,
            maxWidth: Int(CGFloat(clampedWidth) * 0.85),
            fontSize: fontSize,
            fontStyle: fontStyle,
            backgroundStyle: backgroundStyle
        ) else {
            return nil
        }

        var slot = subtitleTexture
        guard let tex = ensureTexture(&slot, width: bmp.width, height: bmp.height, format: .rgba8Unorm) else {
            return nil
        }
        subtitleTexture = tex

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

        cachedSubtitleCueID = cue.id
        cachedSubtitleWidth = clampedWidth
        cachedSubtitleScale = scale
        cachedSubtitleFontStyle = fontStyle
        cachedSubtitleBackgroundStyle = backgroundStyle
        cachedSubtitleSize = CGSize(width: bmp.width, height: bmp.height)
        return (tex, cachedSubtitleSize)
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
}
