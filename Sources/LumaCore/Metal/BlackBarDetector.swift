import CFFmpeg
import CoreVideo
import Foundation

/// Inspects border luminance rows/columns of decoded video frames to detect encoded letterbox/pillarbox
/// black bars while applying multi-frame hysteresis so fade-to-black scenes never cause aspect jitter.
public final class BlackBarCropTracker: @unchecked Sendable {
    private var lastSampleTime: CFAbsoluteTime = 0
    private var candidateCrop: NormalizedCropRect = .full
    private var candidateConfirmCount: Int = 0
    public private(set) var activeCrop: NormalizedCropRect = .full

    public init() {}

    public func reset() {
        lastSampleTime = 0
        candidateCrop = .full
        candidateConfirmCount = 0
        activeCrop = .full
    }

    @discardableResult
    public func updateIfNeeded(frame: DecodedVideoFrame, forceSample: Bool = false) -> NormalizedCropRect {
        let now = CFAbsoluteTimeGetCurrent()
        if !forceSample && (now - lastSampleTime) < 0.9 {
            return activeCrop
        }
        lastSampleTime = now

        guard let detected = Self.detectCrop(in: frame) else {
            // Keep existing stable crop during dark/fade-to-black frames instead of snapping back.
            return activeCrop
        }

        if Self.approximatelyEqual(detected, activeCrop, tolerance: 0.018) {
            candidateCrop = detected
            candidateConfirmCount = 0
            return activeCrop
        }

        if Self.approximatelyEqual(detected, candidateCrop, tolerance: 0.018) {
            candidateConfirmCount += 1
        } else {
            candidateCrop = detected
            candidateConfirmCount = 1
        }

        if candidateConfirmCount >= 3 || forceSample {
            activeCrop = detected
            candidateConfirmCount = 0
        }
        return activeCrop
    }

    private static func approximatelyEqual(
        _ a: NormalizedCropRect,
        _ b: NormalizedCropRect,
        tolerance: Float
    ) -> Bool {
        abs(a.x - b.x) < tolerance &&
            abs(a.y - b.y) < tolerance &&
            abs(a.width - b.width) < tolerance &&
            abs(a.height - b.height) < tolerance
    }

    /// Evaluates normalized luma grid `(width x height)` row-by-row and column-by-column.
    /// Returns `nil` when the scene itself is mostly black/fading to avoid false cropping.
    public static func detectCropFromNormalizedLuma(
        width: Int,
        height: Int,
        isLimitedRange: Bool,
        sampleLuma: (_ x: Int, _ y: Int) -> Float
    ) -> NormalizedCropRect? {
        guard width >= 32, height >= 32 else { return nil }

        let blackFloor: Float = isLimitedRange ? (16.0 / 255.0) : 0.0
        let barThreshold: Float = blackFloor + 0.042
        let colStep = max(1, width / 36)
        let rowStep = max(1, height / 24)

        // Ensure frame center actually contains visible picture detail (prevents false crop on fade-to-black).
        var interiorPeak: Float = 0
        let yMin = height / 4
        let yMax = (height * 3) / 4
        let xMin = width / 4
        let xMax = (width * 3) / 4
        for y in stride(from: yMin, to: yMax, by: max(1, (yMax - yMin) / 8)) {
            for x in stride(from: xMin, to: xMax, by: max(1, (xMax - xMin) / 8)) {
                interiorPeak = max(interiorPeak, sampleLuma(x, y))
            }
        }
        guard interiorPeak > blackFloor + 0.12 else {
            return nil
        }

        func rowIsBlack(_ y: Int) -> Bool {
            for x in stride(from: 0, to: width, by: colStep) {
                if sampleLuma(x, y) > barThreshold {
                    return false
                }
            }
            return true
        }

        func colIsBlack(_ x: Int) -> Bool {
            for y in stride(from: 0, to: height, by: rowStep) {
                if sampleLuma(x, y) > barThreshold {
                    return false
                }
            }
            return true
        }

        let maxCropRows = (height * 32) / 100
        let maxCropCols = (width * 30) / 100

        var topCrop = 0
        for y in stride(from: 0, to: maxCropRows, by: 2) {
            if !rowIsBlack(y) { break }
            topCrop = y + 2
        }

        var bottomCrop = 0
        for offset in stride(from: 0, to: maxCropRows, by: 2) {
            let y = height - 1 - offset
            if !rowIsBlack(y) { break }
            bottomCrop = offset + 2
        }

        var leftCrop = 0
        for x in stride(from: 0, to: maxCropCols, by: 2) {
            if !colIsBlack(x) { break }
            leftCrop = x + 2
        }

        var rightCrop = 0
        for offset in stride(from: 0, to: maxCropCols, by: 2) {
            let x = width - 1 - offset
            if !colIsBlack(x) { break }
            rightCrop = offset + 2
        }

        // Ignore tiny 1-2% overscan margins unless symmetrical letterbox/pillarbox exceeds 4%.
        let verticalFraction = Float(topCrop + bottomCrop) / Float(height)
        let horizontalFraction = Float(leftCrop + rightCrop) / Float(width)
        if verticalFraction < 0.04 {
            topCrop = 0
            bottomCrop = 0
        }
        if horizontalFraction < 0.04 {
            leftCrop = 0
            rightCrop = 0
        }

        // Snap slightly inside bar boundaries (+1 px) to eliminate half-lit compression edge halo.
        let safeTop = topCrop > 0 ? min(maxCropRows, topCrop + 1) : 0
        let safeBottom = bottomCrop > 0 ? min(maxCropRows, bottomCrop + 1) : 0
        let safeLeft = leftCrop > 0 ? min(maxCropCols, leftCrop + 1) : 0
        let safeRight = rightCrop > 0 ? min(maxCropCols, rightCrop + 1) : 0

        let nx = Float(safeLeft) / Float(width)
        let ny = Float(safeTop) / Float(height)
        let nw = Float(max(1, width - safeLeft - safeRight)) / Float(width)
        let nh = Float(max(1, height - safeTop - safeBottom)) / Float(height)

        return NormalizedCropRect(x: nx, y: ny, width: nw, height: nh)
    }

    public static func detectCrop(in frame: DecodedVideoFrame) -> NormalizedCropRect? {
        let limited = frame.colorInfo.range == .limited

        switch frame.storage {
        case .pixelBuffer(let box):
            let pb = box.buffer
            guard CVPixelBufferLockBaseAddress(pb, .readOnly) == kCVReturnSuccess else { return nil }
            defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }

            let fmt = CVPixelBufferGetPixelFormatType(pb)
            if fmt == kCVPixelFormatType_32BGRA {
                guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else { return nil }
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                let stride = CVPixelBufferGetBytesPerRow(pb)
                return detectCropFromNormalizedLuma(width: w, height: h, isLimitedRange: false) { x, y in
                    let px = base.advanced(by: y * stride + x * 4)
                    let b = Float(px[0]) / 255.0
                    let g = Float(px[1]) / 255.0
                    let r = Float(px[2]) / 255.0
                    return 0.2126 * r + 0.7152 * g + 0.0722 * b
                }
            }

            guard let yBase = CVPixelBufferGetBaseAddressOfPlane(pb, 0) else { return nil }
            let w = CVPixelBufferGetWidthOfPlane(pb, 0)
            let h = CVPixelBufferGetHeightOfPlane(pb, 0)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
            let is10Bit = (fmt == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                           fmt == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)
            if is10Bit {
                let ptr = yBase.assumingMemoryBound(to: UInt16.self)
                let rowElems = stride / 2
                return detectCropFromNormalizedLuma(width: w, height: h, isLimitedRange: limited) { x, y in
                    Float(ptr[y * rowElems + x]) / 65535.0
                }
            } else {
                let ptr = yBase.assumingMemoryBound(to: UInt8.self)
                return detectCropFromNormalizedLuma(width: w, height: h, isLimitedRange: limited) { x, y in
                    Float(ptr[y * stride + x]) / 255.0
                }
            }

        case .softwareFrame(let frameBox):
            let avf = frameBox.pointer.pointee
            guard let yData = avf.data.0 else { return nil }
            let w = Int(avf.width)
            let h = Int(avf.height)
            let stride = Int(avf.linesize.0)
            let pixFmt = AVPixelFormat(rawValue: avf.format)
            let desc = av_pix_fmt_desc_get(pixFmt)
            let depth = desc != nil ? Int(desc!.pointee.comp.0.depth) : 8
            if depth > 8 {
                let maxVal = Float((1 << depth) - 1)
                let ptr = UnsafeRawPointer(yData).assumingMemoryBound(to: UInt16.self)
                let rowElems = stride / 2
                return detectCropFromNormalizedLuma(width: w, height: h, isLimitedRange: limited) { x, y in
                    Float(ptr[y * rowElems + x]) / maxVal
                }
            }
            return detectCropFromNormalizedLuma(width: w, height: h, isLimitedRange: limited) { x, y in
                Float(yData[y * stride + x]) / 255.0
            }
        }
    }
}
