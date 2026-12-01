@preconcurrency import AVFoundation
import CFFmpeg
import CoreAudio
import Foundation

/// Pull-based CoreAudio playback engine backed by AVAudioEngine + AVAudioUnitTimePitch.
public final class AudioEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let timePitch = AVAudioUnitTimePitch()
    private var sourceNode: AVAudioSourceNode?
    private let ringBuffer: SPSCAudioRingBuffer
    private let sampleRate: Double

    private let playingFlagPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let controlQueue = DispatchQueue(label: "com.luma.audio.control", qos: .userInitiated)
    private let stateLock = NSLock()

    // Owned by controlQueue.
    private var isStarted = false
    private var isMuted = false
    private var storedVolume: Float = 0.65
    private var rateValue: Double = 1.0
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?

    // Lock-guarded atomic snapshot scalars for wait-free clock/UI reads without stalling on CoreAudio IPC.
    private var cachedIsMuted = false
    private var cachedVolume: Float = 0.65
    private var cachedRate: Double = 1.0
    private var cachedOutputLatencySeconds: TimeInterval = 0.0

    public init(ringBuffer: SPSCAudioRingBuffer, sampleRate: Int = 48_000) {
        self.ringBuffer = ringBuffer
        self.sampleRate = Double(sampleRate)
        self.playingFlagPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        ff_atomic_i64_init(playingFlagPtr, 0)

        controlQueue.sync {
            setupGraphOnControlQueue()
            refreshLatencySnapshotOnControlQueue()
        }

        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.controlQueue.async { [weak self] in
                self?.scheduleDebouncedRestartOnControlQueue()
            }
        }

        registerDefaultOutputListener()
    }

    deinit {
        if let observer = configObserver {
            NotificationCenter.default.removeObserver(observer)
            configObserver = nil
        }
        if let listenerBlock = defaultOutputListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                controlQueue,
                listenerBlock
            )
            defaultOutputListenerBlock = nil
        }

        ff_atomic_i64_store_release(playingFlagPtr, 0)
        controlQueue.sync {
            pendingRestartWorkItem?.cancel()
            pendingRestartWorkItem = nil
            isStarted = false
            if engine.isRunning {
                engine.stop()
            }
        }
        playingFlagPtr.deallocate()
    }

    public var currentVolume: Float {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedVolume
    }

    public var muted: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedIsMuted
    }

    public var currentRate: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedRate
    }

    public var outputLatencySeconds: TimeInterval {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedOutputLatencySeconds
    }

    /// Converts downstream wall-clock audio pipeline latency into media-timeline seconds.
    public static func mediaLatencySeconds(wallLatency: TimeInterval, rate: Double) -> TimeInterval {
        let clampedRate = max(0.25, min(4.0, rate))
        return max(0.0, wallLatency) * clampedRate
    }

    public func currentAudioClockPTS(expectedEpoch: UInt64? = nil) -> TimeInterval? {
        stateLock.lock()
        let wallLatency = cachedOutputLatencySeconds
        let rate = cachedRate
        stateLock.unlock()
        let mediaLatency = Self.mediaLatencySeconds(wallLatency: wallLatency, rate: rate)
        return ringBuffer.currentMediaPTS(expectedEpoch: expectedEpoch, outputLatencySeconds: mediaLatency)
    }

    public func start() {
        controlQueue.sync {
            applyMixerVolumeOnControlQueue()
            ff_atomic_i64_store_release(playingFlagPtr, 1)
            guard !engine.isRunning else {
                isStarted = true
                refreshLatencySnapshotOnControlQueue()
                return
            }
            do {
                try engine.start()
                applyMixerVolumeOnControlQueue()
                isStarted = true
            } catch {
                isStarted = false
            }
            refreshLatencySnapshotOnControlQueue()
        }
    }

    public func pause() {
        ff_atomic_i64_store_release(playingFlagPtr, 0)
        controlQueue.sync {
            // Fence pause state updates with controlQueue without touching the real-time render callback.
        }
    }

    public func stop() {
        ff_atomic_i64_store_release(playingFlagPtr, 0)
        controlQueue.sync {
            pendingRestartWorkItem?.cancel()
            pendingRestartWorkItem = nil
            isStarted = false
            if engine.isRunning {
                engine.stop()
            }
            refreshLatencySnapshotOnControlQueue()
        }
    }

    public func setRate(_ rate: Double) {
        let clamped = max(0.25, min(4.0, rate))
        controlQueue.sync {
            rateValue = clamped
            timePitch.rate = Float(clamped)
            timePitch.bypass = abs(clamped - 1.0) < 0.001
            refreshLatencySnapshotOnControlQueue()
        }
    }

    public func resetForSeek() {
        controlQueue.sync {
            timePitch.reset()
            refreshLatencySnapshotOnControlQueue()
        }
    }

    /// Maps a 0...1 UI volume slider position onto a quadratic perceptual amplitude curve.
    public static func mixerGain(for volume: Float) -> Float {
        let clamped = max(0.0, min(1.0, volume))
        return powf(clamped, 2.0)
    }

    public func setVolume(_ volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        controlQueue.sync {
            storedVolume = clamped
            applyMixerVolumeOnControlQueue()
            stateLock.lock()
            cachedVolume = storedVolume
            stateLock.unlock()
        }
    }

    public func setMuted(_ muted: Bool) {
        controlQueue.sync {
            isMuted = muted
            applyMixerVolumeOnControlQueue()
            stateLock.lock()
            cachedIsMuted = isMuted
            stateLock.unlock()
        }
    }

    private func applyMixerVolumeOnControlQueue() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        engine.mainMixerNode.outputVolume = isMuted ? 0.0 : Self.mixerGain(for: storedVolume)
    }

    private func refreshLatencySnapshotOnControlQueue() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        let baseLatency = max(0.0, engine.outputNode.presentationLatency)
        let pitchLatency = timePitch.bypass ? 0.0 : max(0.0, timePitch.latency)
        let totalLatency = baseLatency + pitchLatency

        stateLock.lock()
        cachedOutputLatencySeconds = totalLatency
        cachedRate = rateValue
        cachedVolume = storedVolume
        cachedIsMuted = isMuted
        stateLock.unlock()
    }

    private func registerDefaultOutputListener() {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            self?.scheduleDebouncedRestartOnControlQueue()
        }
        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            controlQueue,
            block
        )
        if status == noErr {
            defaultOutputListenerBlock = block
        }
    }

    private func scheduleDebouncedRestartOnControlQueue() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard isStarted else {
            refreshLatencySnapshotOnControlQueue()
            return
        }
        pendingRestartWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.restartGraphOnControlQueue()
        }
        pendingRestartWorkItem = work
        controlQueue.asyncAfter(deadline: .now() + 0.10, execute: work)
    }

    private func restartGraphOnControlQueue() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        pendingRestartWorkItem = nil
        guard isStarted else {
            refreshLatencySnapshotOnControlQueue()
            return
        }
        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
        timePitch.rate = Float(rateValue)
        timePitch.bypass = abs(rateValue - 1.0) < 0.001
        engine.prepare()
        do {
            try engine.start()
            applyMixerVolumeOnControlQueue()
        } catch {
            isStarted = false
        }
        refreshLatencySnapshotOnControlQueue()
    }

    private func setupGraphOnControlQueue() {
        dispatchPrecondition(condition: .onQueue(controlQueue))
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
        applyMixerVolumeOnControlQueue()
        engine.prepare()
    }
}
