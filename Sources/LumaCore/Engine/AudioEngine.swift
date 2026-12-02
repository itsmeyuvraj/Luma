@preconcurrency import AVFoundation
import CFFmpeg
import CoreAudio
import Foundation

/// Pull-based CoreAudio playback engine backed by AVAudioEngine + AVAudioUnitTimePitch + AVAudioUnitEQ + lock-free Night DRC.
public final class AudioEngine: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let timePitch = AVAudioUnitTimePitch()
    private let eqNode = AVAudioUnitEQ(numberOfBands: 10)
    private var sourceNode: AVAudioSourceNode?
    private let ringBuffer: SPSCAudioRingBuffer
    private let sampleRate: Double

    private let playingFlagPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let preampBitsPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let drcEnabledPtr: UnsafeMutablePointer<FFAtomicInt64>
    private let drcEnvelopePtr: UnsafeMutablePointer<Float>
    private let controlQueue = DispatchQueue(label: "com.luma.audio.control", qos: .userInitiated)
    private let stateLock = NSLock()

    // Owned by controlQueue.
    private var isStarted = false
    private var isMuted = false
    private var storedVolume: Float = 0.65
    private var rateValue: Double = 1.0
    private var graphChannels: Int = 2
    private var mixerState: AudioMixerState = .default
    private var preferredOutputDeviceID: AudioDeviceID?
    private var pendingRestartWorkItem: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?

    // Lock-guarded atomic snapshot scalars for wait-free clock/UI reads without stalling on CoreAudio IPC.
    private var cachedIsMuted = false
    private var cachedVolume: Float = 0.65
    private var cachedRate: Double = 1.0
    private var cachedOutputLatencySeconds: TimeInterval = 0.0
    private var cachedOutputDeviceID: AudioDeviceID = 0
    private var cachedOutputSampleRate: Double = 0.0
    private var cachedOutputHardwareChannels: Int = 2

    public init(ringBuffer: SPSCAudioRingBuffer, sampleRate: Int = 48_000) {
        self.ringBuffer = ringBuffer
        self.sampleRate = Double(sampleRate)
        self.playingFlagPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.preampBitsPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.drcEnabledPtr = UnsafeMutablePointer<FFAtomicInt64>.allocate(capacity: 1)
        self.drcEnvelopePtr = UnsafeMutablePointer<Float>.allocate(capacity: 1)
        self.graphChannels = max(2, min(ringBuffer.maxChannels, ringBuffer.channels))

        ff_atomic_i64_init(playingFlagPtr, 0)
        ff_atomic_i64_init(preampBitsPtr, Int64(bitPattern: UInt64(Float(0.0).bitPattern)))
        ff_atomic_i64_init(drcEnabledPtr, 0)
        drcEnvelopePtr.initialize(to: 0)

        for (idx, freq) in AudioPreset.isoBandFrequencies.enumerated() where idx < eqNode.bands.count {
            let band = eqNode.bands[idx]
            band.filterType = .parametric
            band.frequency = freq
            band.bandwidth = 1.0
            band.gain = 0.0
            band.bypass = false
        }
        eqNode.bypass = true

        controlQueue.sync {
            setupGraphOnControlQueue(channels: graphChannels)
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
        preampBitsPtr.deallocate()
        drcEnabledPtr.deallocate()
        drcEnvelopePtr.deinitialize(count: 1)
        drcEnvelopePtr.deallocate()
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

    public var activeOutputDeviceID: AudioDeviceID {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedOutputDeviceID
    }

    public var activeOutputSampleRate: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedOutputSampleRate
    }

    public var hardwareOutputChannelCount: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cachedOutputHardwareChannels
    }

    /// Allocation-free soft-clipper & Night-Mode DRC DSP applied cleanly per sample frame inside the render callback.
    public static func applyDRCAndSoftLimiter(
        channelBuffers: UnsafeBufferPointer<UnsafeMutablePointer<Float>>,
        frameCount: Int,
        preampDB: Float,
        nightModeDRC: Bool,
        envelope: inout Float,
        sampleRate: Double
    ) {
        let chCount = channelBuffers.count
        guard chCount > 0, frameCount > 0 else { return }

        let preamp = powf(10.0, max(-12.0, min(12.0, preampDB)) / 20.0)
        let bypassDSP = abs(preamp - 1.0) < 1e-4 && !nightModeDRC
        if bypassDSP {
            envelope *= 0.9
            return
        }

        let attackCoeff = Float(1.0 - exp(-1.0 / max(1.0, sampleRate * 0.005)))
        let releaseCoeff = Float(1.0 - exp(-1.0 / max(1.0, sampleRate * 0.090)))
        let threshold: Float = 0.08 // ~ -22 dBFS
        let ratioInv: Float = 0.25   // 4:1 compression above threshold
        let makeupGain: Float = nightModeDRC ? 1.55 : 1.0

        for i in 0..<frameCount {
            var drcGain: Float = 1.0
            if nightModeDRC {
                var peak: Float = 0.0
                for c in 0..<chCount {
                    peak = max(peak, abs(channelBuffers[c][i]))
                }
                let coeff = (peak > envelope) ? attackCoeff : releaseCoeff
                envelope += coeff * (peak - envelope)
                if envelope > threshold {
                    let target = threshold + (envelope - threshold) * ratioInv
                    drcGain = min(1.0, target / max(1e-6, envelope))
                }
            }

            let totalGain = preamp * drcGain * makeupGain
            for c in 0..<chCount {
                var sample = channelBuffers[c][i] * totalGain
                let absS = abs(sample)
                if absS > 0.85 {
                    let sign: Float = sample >= 0 ? 1.0 : -1.0
                    let excess = (absS - 0.85) / 0.15
                    sample = sign * (0.85 + 0.15 * tanhf(excess))
                }
                channelBuffers[c][i] = sample
            }
        }
    }

    public func applyMixerState(_ state: AudioMixerState, targetGraphChannels: Int? = nil) {
        controlQueue.sync {
            mixerState = state
            let clampedPreamp = max(-12.0, min(12.0, state.preampDB))
            ff_atomic_i64_store_release(preampBitsPtr, Int64(bitPattern: UInt64(clampedPreamp.bitPattern)))
            ff_atomic_i64_store_release(drcEnabledPtr, state.nightModeDRC ? 1 : 0)

            var hasActiveEQ = false
            for (idx, band) in eqNode.bands.enumerated() where idx < state.bandGains.count {
                let g = max(-12.0, min(12.0, state.bandGains[idx]))
                band.gain = g
                if abs(g) >= 0.05 {
                    hasActiveEQ = true
                }
            }
            eqNode.bypass = !hasActiveEQ

            let desiredChannels = max(2, min(ringBuffer.maxChannels, targetGraphChannels ?? graphChannels))
            if desiredChannels != graphChannels {
                graphChannels = desiredChannels
                rebuildGraphWithChannelsOnControlQueue(channels: desiredChannels)
            } else {
                refreshLatencySnapshotOnControlQueue()
            }
        }
    }

    /// Resolves optimal graph channel count for stereo custom matrix vs spatial multichannel pass-through.
    public func resolvedOutputChannelCount(for mode: AudioOutputChannelMode, sourceAudioChannels: Int) -> Int {
        switch mode {
        case .stereoMix:
            return 2
        case .spatialMultichannel:
            guard sourceAudioChannels > 2 else { return 2 }
            if sourceAudioChannels >= 8 && ringBuffer.maxChannels >= 8 {
                return 8
            }
            return ringBuffer.maxChannels >= 6 ? 6 : 2
        }
    }

    /// Rebinds the output node explicitly (nil tracks the macOS system default output device).
    public func setOutputDevice(_ deviceID: AudioDeviceID?) {
        controlQueue.sync {
            preferredOutputDeviceID = deviceID
            restartGraphOnControlQueue()
        }
    }

    public static func systemDefaultOutputDeviceID() -> AudioDeviceID? {
        var devID: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &devID
        )
        guard status == noErr, devID != 0 else { return nil }
        return devID
    }

    public static func availableOutputDevices() -> [(id: AudioDeviceID, name: String)] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioDeviceID>.size) else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        return deviceIDs.compactMap { id in
            var streamAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreams,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            var streamSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streamAddr, 0, nil, &streamSize) == noErr,
                  streamSize > 0 else {
                return nil
            }
            var cfName: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            var nameAddr = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let nameStatus = withUnsafeMutablePointer(to: &cfName) { ptr in
                AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &nameSize, ptr)
            }
            let name = (nameStatus == noErr) ? (cfName as String) : "Output \(id)"
            return (id: id, name: name)
        }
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
            if let targetID = targetOutputDeviceIDOnControlQueue(),
               currentBoundOutputDeviceIDOnControlQueue() != targetID {
                if engine.isRunning {
                    engine.stop()
                }
                engine.reset()
                _ = bindOutputDeviceIfNeededOnControlQueue(targetID: targetID)
                timePitch.rate = Float(rateValue)
                timePitch.bypass = abs(rateValue - 1.0) < 0.001
                engine.prepare()
            }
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
        let eqLatency = eqNode.bypass ? 0.0 : max(0.0, eqNode.latency)
        let totalLatency = baseLatency + pitchLatency + eqLatency
        let activeDevID = currentBoundOutputDeviceIDOnControlQueue()
        let outFormat = engine.outputNode.outputFormat(forBus: 0)
        let activeRate = outFormat.sampleRate
        let hwChannels = max(2, Int(outFormat.channelCount))

        stateLock.lock()
        cachedOutputLatencySeconds = totalLatency
        cachedOutputDeviceID = activeDevID
        cachedOutputSampleRate = activeRate
        cachedOutputHardwareChannels = hwChannels
        cachedRate = rateValue
        cachedVolume = storedVolume
        cachedIsMuted = isMuted
        stateLock.unlock()
    }

    private func targetOutputDeviceIDOnControlQueue() -> AudioDeviceID? {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        return preferredOutputDeviceID ?? Self.systemDefaultOutputDeviceID()
    }

    private func withOutputAUAudioUnitOnControlQueue(_ body: (AUAudioUnit) -> Void) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
#if compiler(>=6.4)
        if #available(macOS 27.0, *) {
            engine.outputNode.withAUAudioUnit(body)
            return
        }
#endif
        body(engine.outputNode.auAudioUnit)
    }

    private func currentBoundOutputDeviceIDOnControlQueue() -> AudioDeviceID {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        var boundID: AudioDeviceID = 0
        withOutputAUAudioUnitOnControlQueue { au in
            boundID = au.deviceID
        }
        return boundID
    }

    @discardableResult
    private func bindOutputDeviceIfNeededOnControlQueue(targetID: AudioDeviceID) -> Bool {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard targetID != 0, currentBoundOutputDeviceIDOnControlQueue() != targetID else {
            return false
        }
        var didBind = false
        withOutputAUAudioUnitOnControlQueue { au in
            do {
                try au.setDeviceID(targetID)
                didBind = true
            } catch {
                didBind = false
            }
        }
        return didBind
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
        let targetID = targetOutputDeviceIDOnControlQueue()
        let deviceChanged = targetID.map { $0 != currentBoundOutputDeviceIDOnControlQueue() } ?? false
        guard isStarted || deviceChanged else {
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

        let targetID = targetOutputDeviceIDOnControlQueue()
        let deviceChanged = targetID.map { $0 != currentBoundOutputDeviceIDOnControlQueue() } ?? false
        guard isStarted || deviceChanged else {
            refreshLatencySnapshotOnControlQueue()
            return
        }

        if engine.isRunning {
            engine.stop()
        }
        engine.reset()
        if let targetID {
            _ = bindOutputDeviceIfNeededOnControlQueue(targetID: targetID)
        }
        timePitch.rate = Float(rateValue)
        timePitch.bypass = abs(rateValue - 1.0) < 0.001
        engine.prepare()

        guard isStarted else {
            refreshLatencySnapshotOnControlQueue()
            return
        }

        do {
            try engine.start()
            applyMixerVolumeOnControlQueue()
        } catch {
            isStarted = false
        }
        refreshLatencySnapshotOnControlQueue()
    }

    private func rebuildGraphWithChannelsOnControlQueue(channels: Int) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        let wasRunning = isStarted
        if engine.isRunning {
            engine.stop()
        }
        if let oldNode = sourceNode {
            engine.disconnectNodeOutput(oldNode)
            engine.detach(oldNode)
            sourceNode = nil
        }
        engine.disconnectNodeOutput(timePitch)
        engine.disconnectNodeOutput(eqNode)
        if engine.attachedNodes.contains(timePitch) { engine.detach(timePitch) }
        if engine.attachedNodes.contains(eqNode) { engine.detach(eqNode) }
        engine.reset()
        setupGraphOnControlQueue(channels: channels)

        if wasRunning {
            do {
                try engine.start()
                applyMixerVolumeOnControlQueue()
            } catch {
                isStarted = false
            }
        }
        refreshLatencySnapshotOnControlQueue()
    }

    private func audioFormat(forChannels channels: Int) -> AVAudioFormat? {
        let tag: AudioChannelLayoutTag
        switch channels {
        case 8:
            tag = kAudioChannelLayoutTag_MPEG_7_1_C
        case 6:
            tag = kAudioChannelLayoutTag_MPEG_5_1_A
        default:
            tag = kAudioChannelLayoutTag_Stereo
        }
        if channels > 2, let layout = AVAudioChannelLayout(layoutTag: tag) {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: sampleRate,
                interleaved: false,
                channelLayout: layout
            )
        }
        return AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 2,
            interleaved: false
        )
    }

    private func setupGraphOnControlQueue(channels: Int) {
        dispatchPrecondition(condition: .onQueue(controlQueue))
        guard let format = audioFormat(forChannels: channels) else {
            return
        }

        let chCount = Int(format.channelCount)
        let ring = self.ringBuffer
        let playFlag = self.playingFlagPtr
        let preampPtr = self.preampBitsPtr
        let drcPtr = self.drcEnabledPtr
        let envPtr = self.drcEnvelopePtr
        let sr = self.sampleRate

        let node = AVAudioSourceNode(format: format) { _, _, frameCount, audioBufferList -> OSStatus in
            let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
            let count = Int(frameCount)
            guard count > 0, abl.count >= chCount, chCount <= 8 else {
                return noErr
            }

            var p0: UnsafeMutablePointer<Float>?
            var p1: UnsafeMutablePointer<Float>?
            var p2: UnsafeMutablePointer<Float>?
            var p3: UnsafeMutablePointer<Float>?
            var p4: UnsafeMutablePointer<Float>?
            var p5: UnsafeMutablePointer<Float>?
            var p6: UnsafeMutablePointer<Float>?
            var p7: UnsafeMutablePointer<Float>?
            for c in 0..<chCount {
                guard let ptr = abl[c].mData?.assumingMemoryBound(to: Float.self) else {
                    return noErr
                }
                switch c {
                case 0: p0 = ptr
                case 1: p1 = ptr
                case 2: p2 = ptr
                case 3: p3 = ptr
                case 4: p4 = ptr
                case 5: p5 = ptr
                case 6: p6 = ptr
                case 7: p7 = ptr
                default: break
                }
            }
            guard let firstPtr = p0 else { return noErr }
            var ptrs = (
                p0 ?? firstPtr,
                p1 ?? firstPtr,
                p2 ?? firstPtr,
                p3 ?? firstPtr,
                p4 ?? firstPtr,
                p5 ?? firstPtr,
                p6 ?? firstPtr,
                p7 ?? firstPtr
            )
            return withUnsafeMutablePointer(to: &ptrs) { tuplePtr -> OSStatus in
                tuplePtr.withMemoryRebound(to: UnsafeMutablePointer<Float>.self, capacity: 8) { arrPtr in
                    if ff_atomic_i64_load_acquire(playFlag) == 0 {
                        for c in 0..<chCount {
                            arrPtr[c].initialize(repeating: 0, count: count)
                        }
                        return noErr
                    }

                    let bufView = UnsafeBufferPointer(start: arrPtr, count: chCount)
                    _ = ring.readDeinterleaved(into: bufView, frameCount: count)

                    let preampRaw = UInt32(truncatingIfNeeded: ff_atomic_i64_load_acquire(preampPtr))
                    let preampDB = Float(bitPattern: preampRaw)
                    let drcEnabled = ff_atomic_i64_load_acquire(drcPtr) != 0
                    Self.applyDRCAndSoftLimiter(
                        channelBuffers: bufView,
                        frameCount: count,
                        preampDB: preampDB,
                        nightModeDRC: drcEnabled,
                        envelope: &envPtr.pointee,
                        sampleRate: sr
                    )
                    return noErr
                }
            }
        }

        self.sourceNode = node
        timePitch.bypass = abs(rateValue - 1.0) < 0.001
        timePitch.rate = Float(rateValue)
        engine.attach(node)
        engine.attach(timePitch)
        engine.attach(eqNode)
        engine.connect(node, to: timePitch, format: format)
        engine.connect(timePitch, to: eqNode, format: format)
        engine.connect(eqNode, to: engine.mainMixerNode, format: format)
        applyMixerVolumeOnControlQueue()
        engine.prepare()
    }
}
