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
        if let title, !title.isEmpty {
            parts.append(title)
        }
        if let language, !language.isEmpty {
            parts.append(language.uppercased())
        }
        parts.append(codecName.uppercased())
        if kind == .audio, channels > 0 {
            parts.append("\(channels)ch")
        } else if kind == .video, width > 0, height > 0 {
            parts.append("\(width)x\(height)")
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

public struct VideoColorInfo: Hashable, Sendable {
    public let range: VideoColorRange
    public let matrix: VideoColorMatrix
    public let transfer: VideoColorTransfer
    public let isWideGamutBT2020: Bool
    public let masteringMaxLuminance: Float
    public let masteringMinLuminance: Float
    public let maxCLL: UInt32
    public let maxFALL: UInt32

    public var isHDR: Bool {
        transfer == .pq || transfer == .hlg
    }

    public var summaryLabel: String {
        let gamut = isWideGamutBT2020 ? "BT.2020" : (matrix == .bt601 ? "BT.601" : "BT.709")
        let trc: String
        switch transfer {
        case .sdr: trc = "SDR"
        case .pq: trc = "HDR10 (PQ)"
        case .hlg: trc = "HLG"
        }
        return "\(gamut) / \(trc)"
    }

    public static let defaultSDR = VideoColorInfo(
        range: .limited,
        matrix: .bt709,
        transfer: .sdr,
        isWideGamutBT2020: false,
        masteringMaxLuminance: 100,
        masteringMinLuminance: 0.005,
        maxCLL: 0,
        maxFALL: 0
    )

    public init(
        range: VideoColorRange,
        matrix: VideoColorMatrix,
        transfer: VideoColorTransfer,
        isWideGamutBT2020: Bool,
        masteringMaxLuminance: Float,
        masteringMinLuminance: Float,
        maxCLL: UInt32,
        maxFALL: UInt32
    ) {
        self.range = range
        self.matrix = matrix
        self.transfer = transfer
        self.isWideGamutBT2020 = isWideGamutBT2020
        self.masteringMaxLuminance = masteringMaxLuminance
        self.masteringMinLuminance = masteringMinLuminance
        self.maxCLL = maxCLL
        self.maxFALL = maxFALL
    }

    init(ffmpeg meta: FFColorMetadata, height: Int) {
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
        self.masteringMaxLuminance = meta.has_mastering_display != 0 && meta.mastering_max_luminance > 1
            ? meta.mastering_max_luminance
            : 1000.0
        self.masteringMinLuminance = meta.has_mastering_display != 0
            ? meta.mastering_min_luminance
            : 0.005
        self.maxCLL = meta.has_content_light != 0 ? meta.max_cll : 0
        self.maxFALL = meta.has_content_light != 0 ? meta.max_fall : 0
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

    public var id: Int32 { rawValue }

    public var displayName: String {
        switch self {
        case .bilinear: return "Bilinear (Low Power)"
        case .bicubic: return "Bicubic (Balanced)"
        case .lanczos3: return "Lanczos-3 (Sharp)"
        }
    }

    public var shortName: String {
        switch self {
        case .bilinear: return "Bilinear"
        case .bicubic: return "Bicubic"
        case .lanczos3: return "Lanczos-3"
        }
    }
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
        case .ratio16x9: return "16:9 (Widescreen)"
        case .ratio16x10: return "16:10 (Mac Display)"
        case .ratio21x9: return "21:9 (Cinema)"
        case .ratio4x3: return "4:3 (Classic)"
        case .ratio1x1: return "1:1 (Square)"
        case .fill: return "Fill Window (Crop)"
        case .stretch: return "Stretch to Window"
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
        case .avenirNext: return "Avenir Next (Cinema)"
        case .helveticaNeue: return "Helvetica Neue"
        case .sfPro: return "SF Pro Rounded"
        case .serif: return "New York Serif"
        }
    }
}

public enum SubtitleBackgroundStyle: String, CaseIterable, Identifiable, Sendable {
    case shadow = "shadow"
    case softPill = "softPill"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .shadow: return "Drop Shadow (Clean)"
        case .softPill: return "Translucent Pill"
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

public struct SubtitleCue: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let startTime: TimeInterval
    public let endTime: TimeInterval
    public let text: String
    public let bitmap: SubtitleBitmapPayload?

    public init(
        id: UUID = UUID(),
        startTime: TimeInterval,
        endTime: TimeInterval,
        text: String,
        bitmap: SubtitleBitmapPayload? = nil
    ) {
        self.id = id
        self.startTime = startTime
        self.endTime = endTime
        self.text = text
        self.bitmap = bitmap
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
