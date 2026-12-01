@preconcurrency import AVFoundation
import CFFmpeg
import Foundation

/// Pull-based CoreAudio playback engine backed by AVAudioEngine + AVAudioUnitTimePitch.
public final class AudioEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let timePitch = AVAudioUnitTimePitch()
    private var sourceNode: AVAudioSourceNode?
    private let ringBuffer: SPSCAudioRingBuffer
    private let sampleRate: Double

    private let playingFlagPtr: UnsafeMutablePointer<FFAtomicInt64>
    private var isStarted = false
    private var isMuted = false
    private var storedVolume: Float = 0.65
    private var configObserver: NSObjectProtocol?

    public init(ringBuffer: SPSCAudioRingBuffer, sampleRate: Int = 48_000) {
        self.ringBuffer = ringBuffer
        self.sampleRate = Double(sampleRate)
        self.playingFlagPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        ff_atomic_i64_init(playingFlagPtr, 0)

        setupGraph()
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.restartIfNeeded()
        }
    }

    deinit {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        stop()
        playingFlagPtr.deallocate()
    }

    public var currentVolume: Float {
        storedVolume
    }

    public var muted: Bool {
        isMuted
    }

    public var outputLatencySeconds: TimeInterval {
        max(0.0, engine.outputNode.presentationLatency)
    }

    public func currentAudioClockPTS(expectedEpoch: UInt64? = nil) -> TimeInterval? {
        ringBuffer.currentMediaPTS(expectedEpoch: expectedEpoch, outputLatencySeconds: outputLatencySeconds)
    }

    public func start() {
        applyMixerVolume()
        ff_atomic_i64_store_release(playingFlagPtr, 1)
        guard !engine.isRunning else {
            isStarted = true
            return
        }
        do {
            try engine.start()
            applyMixerVolume()
            isStarted = true
        } catch {
            isStarted = false
        }
    }

    public func pause() {
        ff_atomic_i64_store_release(playingFlagPtr, 0)
    }

    public func stop() {
        ff_atomic_i64_store_release(playingFlagPtr, 0)
        isStarted = false
        if engine.isRunning {
            engine.stop()
        }
    }

    public func setRate(_ rate: Double) {
        let clamped = Float(max(0.25, min(4.0, rate)))
        timePitch.rate = clamped
        timePitch.bypass = abs(clamped - 1.0) < 0.001
    }

    /// Maps a 0...1 UI volume slider position onto a quadratic perceptual amplitude curve.
    public static func mixerGain(for volume: Float) -> Float {
        let clamped = max(0.0, min(1.0, volume))
        return powf(clamped, 2.0)
    }

    public func setVolume(_ volume: Float) {
        storedVolume = max(0.0, min(1.0, volume))
        applyMixerVolume()
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        applyMixerVolume()
    }

    private func applyMixerVolume() {
        engine.mainMixerNode.outputVolume = isMuted ? 0.0 : Self.mixerGain(for: storedVolume)
    }

    private func setupGraph() {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        ) else {
            return
        }

        let ring = self.ringBuffer
        let playFlag = self.playingFlagPtr

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }

            let count = Int(frameCount)
            if ff_atomic_i64_load_acquire(playFlag) == 0 {
                leftPtr.initialize(repeating: 0, count: count)
                rightPtr.initialize(repeating: 0, count: count)
                return noErr
            }

            _ = ring.readDeinterleavedStereo(left: leftPtr, right: rightPtr, frameCount: count)
            return noErr
        }

        self.sourceNode = node
        timePitch.bypass = true
        engine.attach(node)
        engine.attach(timePitch)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        applyMixerVolume()
        engine.prepare()
    }

    private func restartIfNeeded() {
        guard isStarted, !engine.isRunning else { return }
        try? engine.start()
        applyMixerVolume()
    }
}
