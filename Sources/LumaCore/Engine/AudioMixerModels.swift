import Foundation

public enum AudioPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case bypass = "bypass"
    case dialogueBoost = "dialogueBoost"
    case nightMode = "nightMode"
    case bassCinema = "bassCinema"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bypass: return "Studio (Bypass)"
        case .dialogueBoost: return "Dialogue Boost"
        case .nightMode: return "Night Mode (DRC)"
        case .bassCinema: return "Bass & Cinema"
        }
    }

    public static let isoBandFrequencies: [Float] = [
        32, 64, 125, 250, 500, 1_000, 2_000, 4_000, 8_000, 16_000
    ]

    public var defaultBandGains: [Float] {
        switch self {
        case .bypass:
            return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .dialogueBoost:
            // Trim muddy sub-bass slightly and gently lift 1–4 kHz vocal presence band.
            return [-2.0, -1.5, -1.0, 0.5, 2.5, 4.5, 5.5, 4.0, 1.5, 0.0]
        case .nightMode:
            // Keep vocals articulate at low listening levels while taming boom and harsh peaks.
            return [-3.0, -2.0, -0.5, 1.0, 2.0, 3.5, 4.0, 2.0, -0.5, -1.5]
        case .bassCinema:
            return [5.0, 4.5, 3.0, 1.0, 0.0, 0.5, 1.5, 2.5, 3.5, 3.0]
        }
    }

    public var defaultPreampDB: Float {
        switch self {
        case .bypass: return 0.0
        case .dialogueBoost: return 3.0
        case .nightMode: return 4.5
        case .bassCinema: return 1.0
        }
    }

    public var enablesNightDRC: Bool {
        self == .nightMode
    }

    public var defaultDownmix: AudioDownmixSettings {
        switch self {
        case .bypass:
            return AudioDownmixSettings(centerGain: 0.707, surroundGain: 0.707, lfeGain: 0.0)
        case .dialogueBoost:
            return AudioDownmixSettings(centerGain: 1.25, surroundGain: 0.55, lfeGain: 0.0)
        case .nightMode:
            return AudioDownmixSettings(centerGain: 1.15, surroundGain: 0.45, lfeGain: 0.0)
        case .bassCinema:
            return AudioDownmixSettings(centerGain: 0.85, surroundGain: 0.80, lfeGain: 0.45)
        }
    }
}

public struct AudioDownmixSettings: Codable, Hashable, Sendable {
    public var centerGain: Float
    public var surroundGain: Float
    public var lfeGain: Float

    public init(centerGain: Float = 0.707, surroundGain: Float = 0.707, lfeGain: Float = 0.0) {
        self.centerGain = max(0.0, min(2.0, centerGain))
        self.surroundGain = max(0.0, min(2.0, surroundGain))
        self.lfeGain = max(0.0, min(2.0, lfeGain))
    }

    public static let `default` = AudioDownmixSettings()
}

public enum AudioOutputChannelMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case stereoMix = "stereoMix"
    case spatialMultichannel = "spatialMultichannel"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .stereoMix: return "Stereo Downmix (Custom Matrix)"
        case .spatialMultichannel: return "Multichannel Spatial (5.1 / 7.1)"
        }
    }
}

public struct AudioMixerState: Codable, Hashable, Sendable {
    public var preset: AudioPreset
    public var bandGains: [Float]
    public var preampDB: Float
    public var nightModeDRC: Bool
    public var downmix: AudioDownmixSettings
    public var channelMode: AudioOutputChannelMode

    public init(
        preset: AudioPreset = .bypass,
        bandGains: [Float] = AudioPreset.bypass.defaultBandGains,
        preampDB: Float = 0.0,
        nightModeDRC: Bool = false,
        downmix: AudioDownmixSettings = .default,
        channelMode: AudioOutputChannelMode = .stereoMix
    ) {
        self.preset = preset
        self.bandGains = bandGains.count == 10 ? bandGains : AudioPreset.bypass.defaultBandGains
        self.preampDB = max(-12.0, min(12.0, preampDB))
        self.nightModeDRC = nightModeDRC
        self.downmix = downmix
        self.channelMode = channelMode
    }

    public static let `default` = AudioMixerState()
}

public struct SilenceInterval: Codable, Hashable, Sendable {
    public let start: TimeInterval
    public let end: TimeInterval

    public init(start: TimeInterval, end: TimeInterval) {
        self.start = start
        self.end = end
    }

    public var duration: TimeInterval {
        max(0.0, end - start)
    }
}

public struct AudioWaveformEnvelope: Codable, Hashable, Sendable {
    public let buckets: [Float]
    public let duration: TimeInterval
    public let silenceIntervals: [SilenceInterval]

    public init(buckets: [Float], duration: TimeInterval, silenceIntervals: [SilenceInterval]) {
        self.buckets = buckets
        self.duration = duration
        self.silenceIntervals = silenceIntervals
    }

    public static let empty = AudioWaveformEnvelope(buckets: [], duration: 0, silenceIntervals: [])
}
