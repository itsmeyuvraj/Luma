import CFFmpeg
import CoreVideo
import Foundation

public enum MediaTrackKind: String, Sendable, CaseIterable {
    case video
    case audio
    case subtitle
}

public struct MediaTrackInfo: Identifiable, Hashable, Sendable {
    public let id: Int32
    public let kind: MediaTrackKind
    public let codecName: String
    public let language: String?
    public let title: String?
    public let isDefault: Bool
    public let width: Int
    public let height: Int
    public let fps: Double
    public let sampleRate: Int
    public let channels: Int

    public var displayName: String {
        var parts: [String] = []
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append(title)
        }
        if let language, !language.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let trimmed = language.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() != "und" {
                let localized = Locale.current.localizedString(forLanguageCode: trimmed) ?? trimmed.uppercased()
                let alreadyIncluded = parts.contains { $0.localizedCaseInsensitiveContains(localized) }
                if !alreadyIncluded {
                    parts.append(localized)
                }
            }
        }
        switch kind {
        case .audio:
            if channels == 1 {
                parts.append("Mono")
            } else if channels == 2 {
                parts.append("Stereo")
            } else if channels == 6 {
                parts.append("5.1 Surround")
            } else if channels == 8 {
                parts.append("7.1 Surround")
            } else if channels > 0 {
                parts.append("\(channels) Channels")
            }
            if parts.isEmpty {
                parts.append(codecName.uppercased())
            }
        case .subtitle:
            let lowerCodec = codecName.lowercased()
            if parts.isEmpty {
                if lowerCodec.contains("pgs") || lowerCodec.contains("dvd") || lowerCodec.contains("vob") {
                    parts.append("Image Subtitles")
                } else {
                    parts.append("Subtitles")
                }
            } else if lowerCodec.contains("pgs") || lowerCodec.contains("dvd") || lowerCodec.contains("vob") {
                parts.append("Image")
            }
        case .video:
            if width > 0, height > 0 {
                parts.append("\(width)×\(height)")
            } else if parts.isEmpty {
                parts.append(codecName.uppercased())
            }
        }
        return parts.joined(separator: " • ")
    }
}

public struct ChapterInfo: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let title: String
    public let startTime: TimeInterval
    public let endTime: TimeInterval
}

public enum VideoColorRange: Int32, Sendable {
    case limited = 0
    case full = 1
}

public enum VideoColorMatrix: Int32, Sendable {
    case bt709 = 0
    case bt601 = 1
    case bt2020 = 2
}

public enum VideoColorTransfer: Int32, Sendable {
    case sdr = 0
    case pq = 1
    case hlg = 2
}

public struct DolbyVisionFrameData: Hashable, Sendable {
    public let profile: UInt8
    public let hasPolynomialReshape: Bool
    public let hasColorMatrices: Bool
    public let yccToRGB: [Float]
    public let yccOffset: [Float]
    public let rgbToLMS: [Float]
    public let numPivots: [UInt8]
    public let pivots: [Float]
    public let polyCoefs: [Float]
    public let trimSlope: Float
    public let trimOffset: Float
    public let trimPower: Float
    public let targetMaxNits: Float
    public let sourceMaxNits: Float
    public let hasHDR10Plus: Bool
    public let hdr10PlusMaxNits: Float

    public init(
        profile: UInt8,
        hasPolynomialReshape: Bool,
        hasColorMatrices: Bool,
        yccToRGB: [Float],
        yccOffset: [Float],
        rgbToLMS: [Float],
        numPivots: [UInt8],
        pivots: [Float],
        polyCoefs: [Float],
        trimSlope: Float = 1.0,
        trimOffset: Float = 0.0,
        trimPower: Float = 1.0,
        targetMaxNits: Float = 0.0,
        sourceMaxNits: Float = 0.0,
        hasHDR10Plus: Bool = false,
        hdr10PlusMaxNits: Float = 0.0
    ) {
        self.profile = profile
        self.hasPolynomialReshape = hasPolynomialReshape
        self.hasColorMatrices = hasColorMatrices
        self.yccToRGB = yccToRGB
        self.yccOffset = yccOffset
        self.rgbToLMS = rgbToLMS
        self.numPivots = numPivots
        self.pivots = pivots
        self.polyCoefs = polyCoefs
        self.trimSlope = trimSlope
        self.trimOffset = trimOffset
        self.trimPower = trimPower
        self.targetMaxNits = targetMaxNits
        self.sourceMaxNits = sourceMaxNits
        self.hasHDR10Plus = hasHDR10Plus
        self.hdr10PlusMaxNits = hdr10PlusMaxNits
    }
}

public struct VideoColorInfo: Hashable, Sendable {
    public let range: VideoColorRange
    public let matrix: VideoColorMatrix
    public let transfer: VideoColorTransfer
    public let isWideGamutBT2020: Bool
    public let masteringMaxLuminance: Float
    public let masteringMinLuminance: Float
    public let maxCLL: UInt32
    public let maxFALL: UInt32
    public let dovi: DolbyVisionFrameData?

    public var isHDR: Bool {
        transfer == .pq || transfer == .hlg || (dovi != nil)
    }

    public var summaryLabel: String {
        if let dovi {
            if dovi.profile > 0 {
                return "Dolby Vision"
            }
            if dovi.hasHDR10Plus {
                return "HDR10+"
            }
        }
        switch transfer {
        case .sdr: return "Standard (SDR)"
        case .pq: return "HDR10"
        case .hlg: return "HLG HDR"
        }
    }

    public static let defaultSDR = VideoColorInfo(
        range: .limited,
        matrix: .bt709,
        transfer: .sdr,
        isWideGamutBT2020: false,
        masteringMaxLuminance: 100,
        masteringMinLuminance: 0.005,
        maxCLL: 0,
        maxFALL: 0,
        dovi: nil
    )

    public init(
        range: VideoColorRange,
        matrix: VideoColorMatrix,
        transfer: VideoColorTransfer,
        isWideGamutBT2020: Bool,
        masteringMaxLuminance: Float,
        masteringMinLuminance: Float,
        maxCLL: UInt32,
        maxFALL: UInt32,
        dovi: DolbyVisionFrameData? = nil
    ) {
        self.range = range
        self.matrix = matrix
        self.transfer = transfer
        self.isWideGamutBT2020 = isWideGamutBT2020
        self.masteringMaxLuminance = masteringMaxLuminance
        self.masteringMinLuminance = masteringMinLuminance
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
        self.dovi = dovi
    }

    init(ffmpeg meta: FFColorMetadata, height: Int, streamDoViProfile: UInt8 = 0) {
        let fullRange = meta.color_range == Int32(AVCOL_RANGE_JPEG.rawValue)
        self.range = fullRange ? .full : .limited

        switch meta.colorspace {
        case Int32(AVCOL_SPC_BT2020_NCL.rawValue), Int32(AVCOL_SPC_BT2020_CL.rawValue):
            self.matrix = .bt2020
        case Int32(AVCOL_SPC_BT470BG.rawValue), Int32(AVCOL_SPC_SMPTE170M.rawValue):
            self.matrix = .bt601
        case Int32(AVCOL_SPC_BT709.rawValue):
            self.matrix = .bt709
        default:
            self.matrix = height >= 720 ? .bt709 : .bt601
        }

        switch meta.color_trc {
        case Int32(AVCOL_TRC_SMPTE2084.rawValue):
            self.transfer = .pq
        case Int32(AVCOL_TRC_ARIB_STD_B67.rawValue):
            self.transfer = .hlg
        default:
            self.transfer = .sdr
        }

        self.isWideGamutBT2020 = meta.color_primaries == Int32(AVCOL_PRI_BT2020.rawValue)
        let dynamicPeak = max(meta.dovi_source_max_nits, meta.hdr10_plus_max_nits)
        let baseMax = (meta.has_mastering_display != 0 && meta.mastering_max_luminance > 1)
            ? meta.mastering_max_luminance
            : 1000.0
        self.masteringMaxLuminance = dynamicPeak > 1.0 ? dynamicPeak : baseMax
        self.masteringMinLuminance = meta.has_mastering_display != 0
            ? meta.mastering_min_luminance
            : 0.005
        self.maxCLL = meta.has_content_light != 0 ? meta.max_cll : 0
        self.maxFALL = meta.has_content_light != 0 ? meta.max_fall : 0

        if meta.has_dovi != 0 || meta.has_hdr10_plus != 0 || streamDoViProfile > 0 {
            let resolvedProfile = meta.dovi_profile > 0 ? meta.dovi_profile : streamDoViProfile
            var copyMeta = meta
            let ycc = withUnsafeBytes(of: &copyMeta.dovi_ycc_to_rgb) { Array($0.bindMemory(to: Float.self)) }
            let off = withUnsafeBytes(of: &copyMeta.dovi_ycc_to_rgb_offset) { Array($0.bindMemory(to: Float.self)) }
            let lms = withUnsafeBytes(of: &copyMeta.dovi_rgb_to_lms) { Array($0.bindMemory(to: Float.self)) }
            let numP = withUnsafeBytes(of: &copyMeta.dovi_num_pivots) { Array($0.bindMemory(to: UInt8.self)) }
            let pivots = withUnsafeBytes(of: &copyMeta.dovi_pivots) { Array($0.bindMemory(to: Float.self)) }
            let coefs = withUnsafeBytes(of: &copyMeta.dovi_poly_coef) { Array($0.bindMemory(to: Float.self)) }

            self.dovi = DolbyVisionFrameData(
                profile: resolvedProfile,
                hasPolynomialReshape: meta.dovi_has_poly != 0,
                hasColorMatrices: meta.dovi_has_color != 0,
                yccToRGB: ycc,
                yccOffset: off,
                rgbToLMS: lms,
                numPivots: numP,
                pivots: pivots,
                polyCoefs: coefs,
                trimSlope: meta.dovi_trim_slope,
                trimOffset: meta.dovi_trim_offset,
                trimPower: meta.dovi_trim_power,
                targetMaxNits: meta.dovi_target_max_nits,
                sourceMaxNits: meta.dovi_source_max_nits,
                hasHDR10Plus: meta.has_hdr10_plus != 0,
                hdr10PlusMaxNits: meta.hdr10_plus_max_nits
            )
        } else {
            self.dovi = nil
        }
    }
}

public final class AVFrameBox: @unchecked Sendable {
    public let pointer: UnsafeMutablePointer<AVFrame>

    public init() {
        guard let allocated = av_frame_alloc() else {
            fatalError("Failed to allocate AVFrame")
        }
        self.pointer = allocated
    }

    public init(movingFrom source: UnsafeMutablePointer<AVFrame>) {
        guard let allocated = av_frame_alloc() else {
            fatalError("Failed to allocate AVFrame")
        }
        av_frame_move_ref(allocated, source)
        self.pointer = allocated
    }

    deinit {
        var ptr: UnsafeMutablePointer<AVFrame>? = pointer
        av_frame_free(&ptr)
    }
}

public final class AVPacketBox: @unchecked Sendable {
    public let pointer: UnsafeMutablePointer<AVPacket>
    public let epoch: UInt64

    public init(movingFrom source: UnsafeMutablePointer<AVPacket>, epoch: UInt64) {
        guard let allocated = av_packet_alloc() else {
            fatalError("Failed to allocate AVPacket")
        }
        av_packet_move_ref(allocated, source)
        self.pointer = allocated
        self.epoch = epoch
    }

    public var byteSize: Int {
        Int(pointer.pointee.size)
    }

    deinit {
        var ptr: UnsafeMutablePointer<AVPacket>? = pointer
        av_packet_free(&ptr)
    }
}

public final class PixelBufferBox: @unchecked Sendable {
    public let buffer: CVPixelBuffer

    public init(_ buffer: CVPixelBuffer) {
        self.buffer = buffer
    }
}

public enum VideoFrameStorage: Sendable {
    case pixelBuffer(PixelBufferBox)
    case softwareFrame(AVFrameBox)
}

public struct DecodedVideoFrame: Sendable {
    public let storage: VideoFrameStorage
    public let pts: TimeInterval
    public let duration: TimeInterval
    public let epoch: UInt64
    public let width: Int
    public let height: Int
    public let isHardware: Bool
    public let bitDepth: Int
    public let colorInfo: VideoColorInfo

    public init(
        storage: VideoFrameStorage,
        pts: TimeInterval,
        duration: TimeInterval,
        epoch: UInt64,
        width: Int,
        height: Int,
        isHardware: Bool,
        bitDepth: Int,
        colorInfo: VideoColorInfo
    ) {
        self.storage = storage
        self.pts = pts
        self.duration = duration
        self.epoch = epoch
        self.width = width
        self.height = height
        self.isHardware = isHardware
        self.bitDepth = bitDepth
        self.colorInfo = colorInfo
    }
}

public enum PlaybackState: Equatable, Sendable {
    case idle
    case loading
    case playing
    case paused
    case ended
    case failed(String)

    public var isPlayable: Bool {
        switch self {
        case .playing, .paused, .ended:
            return true
        default:
            return false
        }
    }
}

public struct PlaybackStats: Equatable, Sendable {
    public let videoCodec: String
    public let audioCodec: String
    public let isHardwareDecode: Bool
    public let width: Int
    public let height: Int
    public let sourceFPS: Double
    public let renderedFPS: Double
    public let droppedFrames: UInt64
    public let bitDepth: Int
    public let colorDescription: String
    public let isHDR: Bool
    public let edrHeadroom: Float
    public let avSyncOffsetMs: Double
    public let doviProfileLabel: String?
    public let bitrateMbps: Double
    public let bitrateHistoryMbps: [Double]

    public init(
        videoCodec: String,
        audioCodec: String,
        isHardwareDecode: Bool,
        width: Int,
        height: Int,
        sourceFPS: Double,
        renderedFPS: Double,
        droppedFrames: UInt64,
        bitDepth: Int,
        colorDescription: String,
        isHDR: Bool,
        edrHeadroom: Float,
        avSyncOffsetMs: Double,
        doviProfileLabel: String? = nil,
        bitrateMbps: Double = 0,
        bitrateHistoryMbps: [Double] = []
    ) {
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.isHardwareDecode = isHardwareDecode
        self.width = width
        self.height = height
        self.sourceFPS = sourceFPS
        self.renderedFPS = renderedFPS
        self.droppedFrames = droppedFrames
        self.bitDepth = bitDepth
        self.colorDescription = colorDescription
        self.isHDR = isHDR
        self.edrHeadroom = edrHeadroom
        self.avSyncOffsetMs = avSyncOffsetMs
        self.doviProfileLabel = doviProfileLabel
        self.bitrateMbps = bitrateMbps
        self.bitrateHistoryMbps = bitrateHistoryMbps
    }

    public static let empty = PlaybackStats(
        videoCodec: "-",
        audioCodec: "-",
        isHardwareDecode: false,
        width: 0,
        height: 0,
        sourceFPS: 0,
        renderedFPS: 0,
        droppedFrames: 0,
        bitDepth: 8,
        colorDescription: "-",
        isHDR: false,
        edrHeadroom: 1.0,
        avSyncOffsetMs: 0
    )
}

public enum VideoScalingMode: Int32, CaseIterable, Identifiable, Sendable {
    case bilinear = 0
    case bicubic = 1
    case lanczos3 = 2
    case metalFX = 3

    public var id: Int32 { rawValue }

    public var displayName: String {
        switch self {
        case .bilinear: return "Battery Saver"
        case .bicubic: return "Standard"
        case .lanczos3: return "Crisp Detail"
        case .metalFX: return "AI Enhanced"
        }
    }

    public var shortName: String {
        switch self {
        case .bilinear: return "Battery Saver"
        case .bicubic: return "Standard"
        case .lanczos3: return "Crisp"
        case .metalFX: return "AI Enhanced"
        }
    }
}

public struct VideoEnhancementSettings: Hashable, Sendable {
    public var debandStrength: Float
    public var casSharpness: Float
    public var animeRestoreStrength: Float
    public var autoCropBlackBars: Bool

    public init(
        debandStrength: Float = 0.0,
        casSharpness: Float = 0.0,
        animeRestoreStrength: Float = 0.0,
        autoCropBlackBars: Bool = false
    ) {
        self.debandStrength = max(0.0, min(1.0, debandStrength))
        self.casSharpness = max(0.0, min(1.0, casSharpness))
        self.animeRestoreStrength = max(0.0, min(1.0, animeRestoreStrength))
        self.autoCropBlackBars = autoCropBlackBars
    }

    public static let `default` = VideoEnhancementSettings()
}

public struct NormalizedCropRect: Equatable, Hashable, Sendable {
    public let x: Float
    public let y: Float
    public let width: Float
    public let height: Float

    public init(x: Float = 0, y: Float = 0, width: Float = 1, height: Float = 1) {
        self.x = max(0, min(0.45, x))
        self.y = max(0, min(0.45, y))
        self.width = max(0.1, min(1.0 - self.x, width))
        self.height = max(0.1, min(1.0 - self.y, height))
    }

    public static let full = NormalizedCropRect(x: 0, y: 0, width: 1, height: 1)

    public var effectiveAspectScaleWidthFactor: Double {
        Double(width / max(0.1, height))
    }
}

public struct ColorScopeSnapshot: Equatable, Sendable {
    public let columns: Int
    public let rows: Int
    public let lumaWaveform: [UInt8]
    public let redParade: [UInt8]
    public let greenParade: [UInt8]
    public let blueParade: [UInt8]

    public init(
        columns: Int,
        rows: Int,
        lumaWaveform: [UInt8],
        redParade: [UInt8],
        greenParade: [UInt8],
        blueParade: [UInt8]
    ) {
        self.columns = columns
        self.rows = rows
        self.lumaWaveform = lumaWaveform
        self.redParade = redParade
        self.greenParade = greenParade
        self.blueParade = blueParade
    }

    public static let empty = ColorScopeSnapshot(
        columns: 0,
        rows: 0,
        lumaWaveform: [],
        redParade: [],
        greenParade: [],
        blueParade: []
    )
}

public enum VideoAspectRatioMode: String, CaseIterable, Identifiable, Sendable {
    case original = "original"
    case ratio16x9 = "16:9"
    case ratio16x10 = "16:10"
    case ratio21x9 = "21:9"
    case ratio4x3 = "4:3"
    case ratio1x1 = "1:1"
    case fill = "fill"
    case stretch = "stretch"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: return "Original (Auto)"
        case .ratio16x9: return "Widescreen (16:9)"
        case .ratio16x10: return "Mac Screen (16:10)"
        case .ratio21x9: return "Ultrawide Cinema (21:9)"
        case .ratio4x3: return "Classic TV (4:3)"
        case .ratio1x1: return "Square (1:1)"
        case .fill: return "Fill Window"
        case .stretch: return "Stretch to Fit"
        }
    }

    public var shortName: String {
        switch self {
        case .original: return "Auto"
        case .ratio16x9: return "16:9"
        case .ratio16x10: return "16:10"
        case .ratio21x9: return "21:9"
        case .ratio4x3: return "4:3"
        case .ratio1x1: return "1:1"
        case .fill: return "Fill"
        case .stretch: return "Stretch"
        }
    }

    public var fixedAspectRatio: Double? {
        switch self {
        case .ratio16x9: return 16.0 / 9.0
        case .ratio16x10: return 16.0 / 10.0
        case .ratio21x9: return 21.0 / 9.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio1x1: return 1.0
        case .original, .fill, .stretch: return nil
        }
    }
}

public enum SubtitleFontStyle: String, CaseIterable, Identifiable, Sendable {
    case avenirNext = "avenirNext"
    case helveticaNeue = "helveticaNeue"
    case sfPro = "sfPro"
    case serif = "serif"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .avenirNext: return "Modern Sans"
        case .helveticaNeue: return "Classic Clean"
        case .sfPro: return "Soft Rounded"
        case .serif: return "Book Serif"
        }
    }
}

public enum SubtitleBackgroundStyle: String, CaseIterable, Identifiable, Sendable {
    case shadow = "shadow"
    case softPill = "softPill"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .shadow: return "Soft Shadow"
        case .softPill: return "Dark Box"
        }
    }
}

public struct SubtitleBitmapPayload: Hashable, Sendable {
    public let width: Int
    public let height: Int
    /// Normalized bounding box inside video frame coordinates [0, 1]
    public let normalizedX: Float
    public let normalizedY: Float
    public let normalizedWidth: Float
    public let normalizedHeight: Float
    public let rgbaBytes: [UInt8]

    public init(
        width: Int,
        height: Int,
        normalizedX: Float,
        normalizedY: Float,
        normalizedWidth: Float,
        normalizedHeight: Float,
        rgbaBytes: [UInt8]
    ) {
        self.width = width
        self.height = height
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.normalizedWidth = normalizedWidth
        self.normalizedHeight = normalizedHeight
        self.rgbaBytes = rgbaBytes
    }
}

public struct SubtitleStyleSpan: Hashable, Sendable {
    public let startOffset: Int
    public let length: Int
    public let isBold: Bool
    public let isItalic: Bool
    public let hexRGB: UInt32?

    public init(startOffset: Int, length: Int, isBold: Bool = false, isItalic: Bool = false, hexRGB: UInt32? = nil) {
        self.startOffset = startOffset
        self.length = length
        self.isBold = isBold
        self.isItalic = isItalic
        self.hexRGB = hexRGB
    }
}

public struct SubtitleWordToken: Identifiable, Hashable, Sendable {
    public let id: String
    public let word: String
    public let normalizedX: Float
    public let normalizedY: Float
    public let normalizedWidth: Float
    public let normalizedHeight: Float

    public init(
        word: String,
        normalizedX: Float,
        normalizedY: Float,
        normalizedWidth: Float,
        normalizedHeight: Float
    ) {
        self.id = "\(word)-\(normalizedX)-\(normalizedY)"
        self.word = word
        self.normalizedX = normalizedX
        self.normalizedY = normalizedY
        self.normalizedWidth = normalizedWidth
        self.normalizedHeight = normalizedHeight
    }
}

public struct SubtitleCue: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let text: String
    public let bitmap: SubtitleBitmapPayload?
    public let assAlignment: Int?
    public let assNormalizedPos: SIMD2<Float>?
    public let styleSpans: [SubtitleStyleSpan]

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        bitmap: SubtitleBitmapPayload? = nil,
        assAlignment: Int? = nil,
        assNormalizedPos: SIMD2<Float>? = nil,
        styleSpans: [SubtitleStyleSpan] = []
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.bitmap = bitmap
        self.assAlignment = assAlignment
        self.assNormalizedPos = assNormalizedPos
        self.styleSpans = styleSpans
    }
}

public struct SubtitleSearchResult: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let sourceLabel: String
    public let timestamp: TimeInterval
    public let isChapter: Bool

    public init(
        id: String,
        title: String,
        sourceLabel: String,
        timestamp: TimeInterval,
        isChapter: Bool = false
    ) {
        self.id = id
        self.title = title
        self.sourceLabel = sourceLabel
        self.timestamp = timestamp
        self.isChapter = isChapter
    }
}

public struct ExternalSubtitleOption: Identifiable, Hashable, Sendable {
    public let id: String
    public let url: URL
    public let displayName: String

    public init(url: URL, displayName: String) {
        self.id = url.standardizedFileURL.path
        self.url = url
        self.displayName = displayName
    }
}

public struct MediaMetadata: Sendable {
    public let url: URL
    public let title: String
    public let duration: TimeInterval
    public let videoTracks: [MediaTrackInfo]
    public let audioTracks: [MediaTrackInfo]
    public let subtitleTracks: [MediaTrackInfo]
    public let chapters: [ChapterInfo]

    /// Preferred user-facing label: file name for local files, falling back to container title or URL.
    public var displayName: String {
        if url.isFileURL {
            let fileName = url.lastPathComponent
            if !fileName.isEmpty {
                return fileName
            }
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            return trimmedTitle
        }
        let fallback = url.lastPathComponent
        return fallback.isEmpty ? url.absoluteString : fallback
    }
}
