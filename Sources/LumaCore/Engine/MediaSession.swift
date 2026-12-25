import AppKit
import Foundation
import IOKit.pwr_mgt
import Observation
import QuartzCore

private struct UncheckedSendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) {
        self.value = value
    }
}

@Observable
public final class MediaSession: @unchecked Sendable {
    public private(set) var state: PlaybackState = .idle
    public private(set) var metadata: MediaMetadata?
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var playbackRate: Double = 1.0
    public private(set) var volume: Float = 0.65
    public private(set) var isMuted: Bool = false
    public private(set) var scalingMode: VideoScalingMode = .bicubic
    public private(set) var aspectRatioMode: VideoAspectRatioMode = .original
    public private(set) var subtitleScale: Float = 1.0
    public private(set) var subtitleFontStyle: SubtitleFontStyle = .avenirNext
    public private(set) var subtitleBackgroundStyle: SubtitleBackgroundStyle = .shadow
    public private(set) var subtitleDelay: TimeInterval = 0.0
    public private(set) var audioDelay: TimeInterval = 0.0
    public internal(set) var loopStart: TimeInterval?
    public internal(set) var loopEnd: TimeInterval?

    public private(set) var selectedVideoTrackID: Int32 = -1
    public private(set) var selectedAudioTrackID: Int32 = -1
    public internal(set) var selectedSubtitleTrackID: Int32 = -1
    public internal(set) var externalSubtitleURL: URL?
    public private(set) var externalSubtitleTracks: [ExternalSubtitleOption] = []
    public internal(set) var generatedSubtitleLabel: String?
    public internal(set) var aiSubtitleProgress: SubtitleAIProgress?
    public private(set) var aiSubtitleError: String?
    public private(set) var isLiveAIActive: Bool = false

    public internal(set) var activeSubtitleCue: SubtitleCue?
    public internal(set) var activeSecondarySubtitleCue: SubtitleCue?
    public internal(set) var selectedSecondarySubtitleTrackID: Int32 = -1
    public internal(set) var secondaryExternalSubtitleURL: URL?
    public internal(set) var secondaryGeneratedLabel: String?

    public internal(set) var videoEnhancements: VideoEnhancementSettings = .default
    public internal(set) var autoCropRect: NormalizedCropRect = .full
    public internal(set) var colorScopes: ColorScopeSnapshot = .empty
    public internal(set) var audioMixerState: AudioMixerState = .default
    public internal(set) var hardwareAudioChannels: Int = 2
    public internal(set) var waveformEnvelope: AudioWaveformEnvelope = .empty
    public internal(set) var skipSilenceEnabled: Bool = false
    public internal(set) var skipIntroTarget: TimeInterval?
    public internal(set) var skipIntroLabel: String?
    public internal(set) var clipExportProgress: Double?
    public internal(set) var clipExportError: String?
    public internal(set) var lastExportedClipURL: URL?
    public internal(set) var searchIndexRevision: UInt64 = 0

    public internal(set) var currentChapter: ChapterInfo?
    public internal(set) var stats: PlaybackStats = .empty
    public internal(set) var recentFiles: [MediaHistoryEntry] = []

    public let watchParty = WatchPartyService()
    public let historyStore: PlaybackHistoryStore
    internal let demuxer = Demuxer()
    internal let audioRingBuffer = SPSCAudioRingBuffer(capacityFrames: 65_536, channels: 2, maxChannels: 8, sampleRate: 48_000)
    internal let videoDecoder: VideoDecoder
    internal let audioDecoder: AudioDecoder
    internal let audioEngine: AudioEngine
    internal let subtitleEngine: SubtitleEngine
    internal let thumbnailGenerator = ThumbnailGenerator()
    internal let clock = SyncClock()
    internal let blackBarTracker = BlackBarCropTracker()
    internal var aiTask: Task<Void, Never>?
    internal var waveformTask: Task<Void, Never>?
    internal var exportTask: Task<Void, Never>?
    @ObservationIgnored internal var indexedSubtitleCues: [Int32: [SubtitleCue]] = [:]
    @ObservationIgnored internal var bitrateSamplesMbps: [Double] = []
    @ObservationIgnored internal var lastBitrateSampleTime: CFTimeInterval = CACurrentMediaTime()
    @ObservationIgnored internal var currentBitrateMbps: Double = 0
    @ObservationIgnored internal var baseUserRate: Double = 1.0
    @ObservationIgnored internal var isTemporarilyRampingSilence: Bool = false

    @ObservationIgnored internal let liveAILock = NSLock()
    @ObservationIgnored private var liveAISourceLocale: String?
    @ObservationIgnored private var liveAITargetLanguage: String?
    @ObservationIgnored private var liveAIBilingualMode: Bool = false
    @ObservationIgnored private var liveAISaveSRT: Bool = true
    @ObservationIgnored private var liveStreamRangeStart: TimeInterval = 0
    @ObservationIgnored private var liveStreamLatestPTS: TimeInterval = 0
    @ObservationIgnored private var liveStreamGeneration: UInt64 = 0

    @ObservationIgnored internal let lifecycleLock = NSLock()
    @ObservationIgnored internal let timerLock = NSLock()
    @ObservationIgnored internal let sleepAssertionLock = NSLock()
    @ObservationIgnored internal let frameStateLock = NSLock()
    @ObservationIgnored internal let screenshotLock = NSLock()
    @ObservationIgnored internal var screenshotRenderer: MetalVideoRenderer?
    @ObservationIgnored private var openGeneration: UInt64 = 0
    @ObservationIgnored private var activeAudioEpoch: UInt64 = 0
    @ObservationIgnored private var hasAudioStream = false
    @ObservationIgnored private var hasVideoStream = false
    @ObservationIgnored private var engineIsPlaying = false
    @ObservationIgnored private var engineDuration: TimeInterval = 0
    @ObservationIgnored private var engineAudioDelay: TimeInterval = 0
    @ObservationIgnored internal var engineLoopStart: TimeInterval?
    @ObservationIgnored internal var engineLoopEnd: TimeInterval?
    @ObservationIgnored private var lastPresentedFrame: DecodedVideoFrame?
    @ObservationIgnored private var currentVideoCodecName: String = "-"
    @ObservationIgnored private var currentAudioCodecName: String = "-"
    @ObservationIgnored private var currentSourceFPS: Double = 0
    @ObservationIgnored private var droppedFrameCount: UInt64 = 0
    @ObservationIgnored private var presentedFrameCounter: Int = 0
    @ObservationIgnored private var fpsWindowStart: CFTimeInterval = CACurrentMediaTime()
    @ObservationIgnored private var measuredRenderedFPS: Double = 0
    @ObservationIgnored private var lastAVSyncOffsetMs: Double = 0
    @ObservationIgnored private var currentEDRHeadroom: Float = 1.0
    @ObservationIgnored private var lastHistorySaveTime: CFTimeInterval = 0
    @ObservationIgnored private var lastLoopSeekHostTime: CFTimeInterval = 0
    @ObservationIgnored private var uiRefreshTimer: Timer?
    @ObservationIgnored private var sleepAssertionID: IOPMAssertionID = 0
    @ObservationIgnored private var hasSleepAssertion = false

    @ObservationIgnored public var onFrameNeedsImmediateDisplay: (@Sendable (DecodedVideoFrame) -> Void)?
    @ObservationIgnored public var onPlaybackStateChanged: (@Sendable (PlaybackState) -> Void)?
    @ObservationIgnored public var onPlaybackEnded: (@Sendable () -> Void)?
    @ObservationIgnored public var onLiveAISeekRestartRequested: (@Sendable (_ locale: String, _ targetLanguage: String?, _ bilingualMode: Bool, _ saveSRT: Bool, _ startSeconds: TimeInterval) -> Void)?
    @ObservationIgnored public var onLiveAICancelled: (@Sendable () -> Void)?

    public init(historyStore: PlaybackHistoryStore = PlaybackHistoryStore()) {
        self.historyStore = historyStore
        self.recentFiles = historyStore.recentEntries()
        if let savedFont = UserDefaults.standard.string(forKey: "luma.subtitleFontStyle"),
           let style = SubtitleFontStyle(rawValue: savedFont) {
            self.subtitleFontStyle = style
        }
        if let savedBg = UserDefaults.standard.string(forKey: "luma.subtitleBackgroundStyle"),
           let bg = SubtitleBackgroundStyle(rawValue: savedBg) {
            self.subtitleBackgroundStyle = bg
        }
        let initialVolume: Float
        if let savedVol = UserDefaults.standard.object(forKey: "luma.volume") as? NSNumber {
            initialVolume = max(0.0, min(1.0, savedVol.floatValue))
        } else {
            initialVolume = 0.65
        }
        let initialMuted = UserDefaults.standard.bool(forKey: "luma.isMuted")
        self.volume = initialVolume
        self.isMuted = initialMuted
        self.videoDecoder = VideoDecoder(packetQueue: demuxer.videoPacketQueue)
        self.audioDecoder = AudioDecoder(packetQueue: demuxer.audioPacketQueue, ringBuffer: audioRingBuffer, outputSampleRate: 48_000)
        self.audioEngine = AudioEngine(ringBuffer: audioRingBuffer, sampleRate: 48_000)
        self.audioEngine.setVolume(initialVolume)
        self.audioEngine.setMuted(initialMuted)
        self.hardwareAudioChannels = audioEngine.hardwareOutputChannelCount
        if let mixerData = UserDefaults.standard.data(forKey: "luma.audioMixerState"),
           let savedMixer = try? JSONDecoder().decode(AudioMixerState.self, from: mixerData) {
            self.audioMixerState = savedMixer
            self.audioEngine.applyMixerState(savedMixer)
        }
        self.skipSilenceEnabled = UserDefaults.standard.bool(forKey: "luma.skipSilenceEnabled")
        self.subtitleEngine = SubtitleEngine(packetQueue: demuxer.subtitlePacketQueue)

        videoDecoder.onPostSeekFrameReady = { [weak self] frame in
            guard let self else { return }
            self.setLastPresentedFrame(frame)
            self.onFrameNeedsImmediateDisplay?(frame)
        }

        configureWatchPartyHooks()
    }

    deinit {
        teardownPipeline(updatePublishedState: false, persistProgress: false)
        historyStore.flush()
    }

    /// Flushes any pending asynchronous history persistence synchronously (used on app exit).
    public func flushHistory() {
        historyStore.flush()
    }

    @discardableResult
    public func beginOpenRequest() -> UInt64 {
        bumpOpenGeneration()
    }

    public func open(url: URL, autoPlay: Bool = true, restoreHistory: Bool = true) {
        let gen = bumpOpenGeneration()
        performOpen(url: url, autoPlay: autoPlay, restoreHistory: restoreHistory, generation: gen)
    }

    public func open(url: URL, autoPlay: Bool = true, restoreHistory: Bool = true, expectedGeneration: UInt64) {
        performOpen(url: url, autoPlay: autoPlay, restoreHistory: restoreHistory, generation: expectedGeneration)
    }

    private func performOpen(
        url: URL,
        autoPlay: Bool,
        restoreHistory: Bool,
        generation currentOpenGen: UInt64
    ) {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }

        guard isCurrentOpenGeneration(currentOpenGen) else { return }

        teardownPipeline(updatePublishedState: false, persistProgress: true)
        updateUI {
            guard self.isCurrentOpenGeneration(currentOpenGen) else { return }
            self.resetTransientPublishedState()
            self.state = .loading
            self.currentTime = 0
            self.duration = 0
            self.stats = .empty
        }

        do {
            let meta = try demuxer.open(url: url)
            guard isCurrentOpenGeneration(currentOpenGen) else {
                demuxer.close()
                return
            }

            let savedEntry = restoreHistory ? historyStore.entry(for: url) : nil

            let vIdx = demuxer.activeVideoStreamIndex
            var aIdx = demuxer.activeAudioStreamIndex
            var sIdx = demuxer.activeSubtitleStreamIndex

            if let savedAudio = savedEntry?.audioTrackID,
               meta.audioTracks.contains(where: { $0.id == savedAudio }),
               savedAudio != aIdx {
                _ = demuxer.selectStream(kind: .audio, streamIndex: savedAudio)
                aIdx = savedAudio
            }

            if let savedSub = savedEntry?.subtitleTrackID {
                if savedSub < 0 {
                    _ = demuxer.selectStream(kind: .subtitle, streamIndex: -1)
                    sIdx = -1
                } else if meta.subtitleTracks.contains(where: { $0.id == savedSub }), savedSub != sIdx {
                    _ = demuxer.selectStream(kind: .subtitle, streamIndex: savedSub)
                    sIdx = savedSub
                }
            }

            let vEpoch = demuxer.videoPacketQueue.epoch
            let aEpoch = demuxer.audioPacketQueue.epoch
            let sEpoch = demuxer.subtitlePacketQueue.epoch

            var videoTrackInfo: MediaTrackInfo?
            var audioTrackInfo: MediaTrackInfo?
            var hasVideo = false
            var hasAudio = false

            if vIdx >= 0, let vStream = demuxer.streamPointer(at: vIdx) {
                try videoDecoder.configure(stream: vStream, epoch: vEpoch, allowHardware: true)
                hasVideo = true
                videoTrackInfo = meta.videoTracks.first(where: { $0.id == vIdx })
            }

            if aIdx >= 0, let aStream = demuxer.streamPointer(at: aIdx) {
                audioTrackInfo = meta.audioTracks.first(where: { $0.id == aIdx })
                let srcCh = audioTrackInfo?.channels ?? 2
                let outCh = audioEngine.resolvedOutputChannelCount(for: audioMixerState.channelMode, sourceAudioChannels: srcCh)
                audioEngine.applyMixerState(audioMixerState, targetGraphChannels: outCh)
                try audioDecoder.configure(
                    stream: aStream,
                    epoch: aEpoch,
                    outputChannels: outCh,
                    downmixSettings: audioMixerState.downmix
                )
                setActiveAudioEpoch(aEpoch)
                hasAudio = true
            } else {
                setActiveAudioEpoch(0)
            }

            setStreamPresence(hasVideo: hasVideo, hasAudio: hasAudio)

            guard isCurrentOpenGeneration(currentOpenGen) else {
                teardownPipeline(updatePublishedState: false, persistProgress: false)
                return
            }

            let loadedDirectExternal = loadMatchingDirectExternalSubtitle(for: url, generation: currentOpenGen)
            if loadedDirectExternal {
                if sIdx >= 0 {
                    _ = demuxer.selectStream(kind: .subtitle, streamIndex: -1)
                    sIdx = -1
                }
            } else if sIdx >= 0, let sStream = demuxer.streamPointer(at: sIdx) {
                try? subtitleEngine.configureEmbedded(stream: sStream, epoch: sEpoch)
                subtitleEngine.startEmbeddedDecoder()
            }

            frameStateLock.lock()
            currentVideoCodecName = videoTrackInfo?.codecName.uppercased() ?? "-"
            currentAudioCodecName = audioTrackInfo?.codecName.uppercased() ?? "-"
            currentSourceFPS = videoTrackInfo?.fps ?? 0
            droppedFrameCount = 0
            presentedFrameCounter = 0
            fpsWindowStart = CACurrentMediaTime()
            measuredRenderedFPS = 0
            lastAVSyncOffsetMs = 0
            lastPresentedFrame = nil
            engineDuration = meta.duration
            engineAudioDelay = 0.0
            engineLoopStart = nil
            engineLoopEnd = nil
            engineIsPlaying = autoPlay
            frameStateLock.unlock()

            let resumePTS = restoreHistory ? (historyStore.resumePosition(for: url) ?? 0.0) : 0.0
            clock.reset(to: resumePTS, paused: !autoPlay)
            clock.setRate(playbackRate)

            // Pre-configure seek state BEFORE launching worker threads so resume playback skips decoding frame 0..resumePTS.
            if resumePTS > 0.1 {
                performSeek(to: resumePTS, tolerance: 0.08)
            }

            guard isCurrentOpenGeneration(currentOpenGen) else {
                teardownPipeline(updatePublishedState: false, persistProgress: false)
                return
            }

            demuxer.startReading()
            if hasVideo { videoDecoder.start() }
            if hasAudio { audioDecoder.start() }

            if autoPlay {
                if hasAudio { audioEngine.start() }
                updateSleepAssertion(preventSleep: true)
            }

            if hasVideo {
                thumbnailGenerator.open(url: url, targetWidth: 240)
            }

            let finalAudioIdx = aIdx
            let finalSubIdx = sIdx
            let restoredScaling = savedEntry?.scalingModeRaw.flatMap { VideoScalingMode(rawValue: $0) }
            let restoredAspect = savedEntry?.aspectRatioRaw.flatMap { VideoAspectRatioMode(rawValue: $0) }
            historyStore.saveProgress(
                for: meta.url,
                position: resumePTS,
                duration: meta.duration,
                audioTrackID: finalAudioIdx,
                subtitleTrackID: finalSubIdx,
                scalingMode: restoredScaling,
                aspectRatio: restoredAspect,
                flushImmediately: false
            )
            let updatedRecents = historyStore.recentEntries()
            updateUI {
                guard self.isCurrentOpenGeneration(currentOpenGen) else { return }
                self.metadata = meta
                self.duration = meta.duration
                self.currentTime = resumePTS
                if let restoredScaling {
                    self.scalingMode = restoredScaling
                }
                self.aspectRatioMode = restoredAspect ?? .original
                self.selectedVideoTrackID = vIdx
                self.selectedAudioTrackID = finalAudioIdx
                self.selectedSubtitleTrackID = finalSubIdx
                self.currentChapter = self.chapter(at: resumePTS, in: meta.chapters)
                self.recentFiles = updatedRecents
                self.state = autoPlay ? .playing : .paused
                self.startUITimer(expectedGeneration: currentOpenGen)
            }

            scheduleAsyncExternalSubtitleDiscovery(for: url, generation: currentOpenGen)
            if hasAudio {
                scheduleBackgroundWaveformScan(for: url, audioStreamIndex: aIdx, generation: currentOpenGen)
            }
        } catch {
            teardownPipeline(updatePublishedState: false, persistProgress: false)
            let errMessage = error.localizedDescription
            updateUI {
                guard self.isCurrentOpenGeneration(currentOpenGen) else { return }
                self.resetTransientPublishedState()
                self.state = .failed(errMessage)
            }
        }
    }

    public func close() {
        let closeGen = bumpOpenGeneration()
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        teardownPipeline(updatePublishedState: true, persistProgress: true, expectedGeneration: closeGen)
    }

    private func teardownPipeline(
        updatePublishedState: Bool,
        persistProgress: Bool,
        expectedGeneration: UInt64? = nil
    ) {
        cancelAISubtitles(updatePublishedState: updatePublishedState, expectedGeneration: expectedGeneration)
        waveformTask?.cancel()
        waveformTask = nil
        exportTask?.cancel()
        exportTask = nil
        blackBarTracker.reset()
        indexedSubtitleCues.removeAll()
        if isTemporarilyRampingSilence {
            isTemporarilyRampingSilence = false
            applyEffectivePlaybackRate(baseUserRate)
        }
        if persistProgress {
            persistPlaybackProgress()
        }
        updateSleepAssertion(preventSleep: false)
        stopUITimer()

        audioEngine.stop()
        videoDecoder.beginStop()
        audioDecoder.beginStop()
        subtitleEngine.beginStopEmbeddedDecoder()
        demuxer.beginClose()

        videoDecoder.finishStop()
        audioDecoder.finishStop()
        subtitleEngine.finishStopEmbeddedDecoder()
        subtitleEngine.clearExternal()
        subtitleEngine.clearSecondary()
        thumbnailGenerator.close()
        demuxer.finishClose()
        audioRingBuffer.reset(initialPTS: 0, epoch: 0)

        frameStateLock.lock()
        engineIsPlaying = false
        engineDuration = 0
        engineAudioDelay = 0.0
        engineLoopStart = nil
        engineLoopEnd = nil
        lastPresentedFrame = nil
        hasVideoStream = false
        hasAudioStream = false
        activeAudioEpoch = 0
        frameStateLock.unlock()

        guard updatePublishedState else { return }

        let updatedRecents = historyStore.recentEntries()
        updateUI {
            if let expectedGeneration, !self.isCurrentOpenGeneration(expectedGeneration) {
                return
            }
            self.resetTransientPublishedState()
            self.recentFiles = updatedRecents
            self.state = .idle
        }
    }

    private func resetTransientPublishedState() {
        metadata = nil
        activeSubtitleCue = nil
        activeSecondarySubtitleCue = nil
        selectedSecondarySubtitleTrackID = -1
        secondaryExternalSubtitleURL = nil
        secondaryGeneratedLabel = nil
        autoCropRect = .full
        colorScopes = .empty
        waveformEnvelope = .empty
        skipIntroTarget = nil
        skipIntroLabel = nil
        clipExportProgress = nil
        clipExportError = nil
        lastExportedClipURL = nil
        searchIndexRevision &+= 1
        bitrateSamplesMbps = []
        currentBitrateMbps = 0
        currentChapter = nil
        subtitleDelay = 0.0
        audioDelay = 0.0
        loopStart = nil
        loopEnd = nil
        selectedVideoTrackID = -1
        selectedAudioTrackID = -1
        selectedSubtitleTrackID = -1
        externalSubtitleURL = nil
        externalSubtitleTracks = []
        generatedSubtitleLabel = nil
        aiSubtitleProgress = nil
        aiSubtitleError = nil
        aspectRatioMode = .original
    }

    public func refreshRecentFiles() {
        let entries = historyStore.recentEntries()
        updateUI { [weak self] in
            self?.recentFiles = entries
        }
    }

    public func removeRecentFile(fileKey: String) {
        historyStore.removeEntry(forFileKey: fileKey)
        refreshRecentFiles()
    }

    public func clearRecentFiles() {
        historyStore.clearAll()
        refreshRecentFiles()
    }

    public func play() {
        guard state == .paused || state == .ended else { return }
        if state == .ended {
            seek(to: 0)
        }
        setEnginePlaying(true)
        clock.setPaused(false)
        if getStreamPresence().hasAudio { audioEngine.start() }
        updateSleepAssertion(preventSleep: true)
        let pts = clock.currentMediaTime()
        watchParty.broadcastHostPlayPause(isPlaying: true, currentPTS: pts, rate: baseUserRate)
        updateUI { self.state = .playing }
    }

    public func pause() {
        guard state == .playing else { return }
        setEnginePlaying(false)
        clock.setPaused(true)
        audioEngine.pause()
        updateSleepAssertion(preventSleep: false)
        persistPlaybackProgress()
        let pts = clock.currentMediaTime()
        watchParty.broadcastHostPlayPause(isPlaying: false, currentPTS: pts, rate: baseUserRate)
        let updatedRecents = historyStore.recentEntries()
        updateUI {
            self.recentFiles = updatedRecents
            self.state = .paused
        }
    }

    public func togglePlayPause() {
        if state == .playing {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: TimeInterval) {
        guard metadata != nil else { return }
        let maxSeekTarget = duration > 0.5 ? duration - 0.25 : duration
        let clamped = max(0, duration > 0 ? min(maxSeekTarget, seconds) : seconds)
        let isCurrentlyPaused = (state != .playing)
        setEnginePlaying(!isCurrentlyPaused)

        clock.reset(to: clamped, paused: isCurrentlyPaused)
        performSeek(to: clamped, tolerance: 0.04)

        handleSeekForLiveAI(targetPTS: clamped)
        watchParty.broadcastHostSeek(targetPTS: clamped, isPlaying: !isCurrentlyPaused, rate: baseUserRate)

        updateUI {
            self.currentTime = clamped
            if self.state == .ended {
                self.state = .paused
            }
        }
    }

    public func seekRelative(_ deltaSeconds: TimeInterval) {
        seek(to: clock.currentMediaTime() + deltaSeconds)
    }

    public func stepForwardFrame() {
        guard getStreamPresence().hasVideo else { return }
        if state == .playing {
            pause()
        }
        let current = getLastPresentedFrame()
        while let next = videoDecoder.frameQueue.popBlocking(timeout: 0.25) {
            if let current,
               next.epoch == current.epoch,
               abs(next.pts - current.pts) < 1e-6 {
                continue
            }
            setLastPresentedFrame(next)
            clock.reset(to: next.pts, paused: true)
            onFrameNeedsImmediateDisplay?(next)
            updateUI {
                self.currentTime = next.pts
            }
            return
        }
    }

    public func stepBackwardFrame() {
        guard getStreamPresence().hasVideo, metadata != nil else { return }
        if state == .playing {
            pause()
        }
        frameStateLock.lock()
        let currentFrame = lastPresentedFrame
        let sourceFPS = currentSourceFPS
        frameStateLock.unlock()
        let curPTS = currentFrame?.pts ?? clock.currentMediaTime()
        let frameDur = currentFrame?.duration ?? (sourceFPS > 0 ? 1.0 / sourceFPS : (1.0 / 30.0))
        let targetPTS = max(0.0, curPTS - frameDur * 0.55)
        clock.reset(to: max(0.0, curPTS - frameDur), paused: true)
        performSeek(to: targetPTS, tolerance: 0.002)
        updateUI {
            self.currentTime = max(0.0, curPTS - frameDur)
        }
    }

    public func adjustAudioDelay(_ deltaSeconds: TimeInterval) {
        frameStateLock.lock()
        engineAudioDelay += deltaSeconds
        let newDelay = engineAudioDelay
        frameStateLock.unlock()
        updateUI { self.audioDelay = newDelay }
    }

    public func resetAudioDelay() {
        frameStateLock.lock()
        engineAudioDelay = 0.0
        frameStateLock.unlock()
        updateUI { self.audioDelay = 0.0 }
    }

    public func toggleABLoop() {
        let now = clock.currentMediaTime()
        frameStateLock.lock()
        let curStart = engineLoopStart
        let curEnd = engineLoopEnd
        frameStateLock.unlock()

        if curStart == nil {
            frameStateLock.lock()
            engineLoopStart = now
            frameStateLock.unlock()
            updateUI { self.loopStart = now }
        } else if curEnd == nil {
            let start = curStart ?? 0
            let (a, b) = now >= start ? (start, max(start + 0.25, now)) : (now, max(now + 0.25, start))
            frameStateLock.lock()
            engineLoopStart = a
            engineLoopEnd = b
            frameStateLock.unlock()
            updateUI {
                self.loopStart = a
                self.loopEnd = b
            }
            seek(to: a)
        } else {
            clearABLoop()
        }
    }

    public func clearABLoop() {
        frameStateLock.lock()
        engineLoopStart = nil
        engineLoopEnd = nil
        frameStateLock.unlock()
        updateUI {
            self.loopStart = nil
            self.loopEnd = nil
        }
    }

    public func captureScreenshot(to directoryURL: URL? = nil, renderer: MetalVideoRenderer? = nil) -> URL? {
        guard let frame = getLastPresentedFrame() else { return nil }
        let cue = currentSubtitleCueForRender()
        let secCue = currentSecondarySubtitleCueForRender()
        let crop = videoEnhancements.autoCropBlackBars ? autoCropRect : .full
        screenshotLock.lock()
        if renderer == nil && screenshotRenderer == nil {
            screenshotRenderer = MetalVideoRenderer()
        }
        guard let activeRenderer = renderer ?? screenshotRenderer else {
            screenshotLock.unlock()
            return nil
        }
        let pngData = activeRenderer.renderToPNGData(
            frame: frame,
            subtitleCue: cue,
            secondarySubtitleCue: secCue,
            edrHeadroom: currentEDRHeadroom,
            scalingMode: scalingMode,
            subtitleScale: subtitleScale,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            enhancements: videoEnhancements,
            cropRect: crop
        )
        screenshotLock.unlock()
        guard let pngData else {
            return nil
        }

        let targetDir = directoryURL ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Luma", isDirectory: true)
            ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let rawTitle = metadata?.title ?? "Capture"
        let safeTitle = rawTitle
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = formatter.string(from: Date())
        let baseName = "Luma_\(safeTitle)_\(stamp)"

        screenshotLock.lock()
        defer { screenshotLock.unlock() }
        var outURL = targetDir.appendingPathComponent("\(baseName).png")
        var suffix = 2
        while FileManager.default.fileExists(atPath: outURL.path) {
            outURL = targetDir.appendingPathComponent("\(baseName)_\(suffix).png")
            suffix += 1
        }

        do {
            try pngData.write(to: outURL, options: [.atomic])
            return outURL
        } catch {
            return nil
        }
    }

    public func setRate(_ newRate: Double) {
        let clamped = max(0.25, min(4.0, newRate))
        baseUserRate = clamped
        isTemporarilyRampingSilence = false
        applyEffectivePlaybackRate(clamped)
        watchParty.broadcastHostPlayPause(isPlaying: state == .playing, currentPTS: clock.currentMediaTime(), rate: clamped)
    }

    internal func applyEffectivePlaybackRate(_ rate: Double) {
        let clamped = max(0.25, min(4.0, rate))
        clock.setRate(clamped)
        audioEngine.setRate(clamped)
        updateUI { self.playbackRate = clamped }
    }

    public func setVolume(_ newVolume: Float) {
        let clamped = max(0.0, min(1.0, newVolume))
        UserDefaults.standard.set(clamped, forKey: "luma.volume")
        audioEngine.setVolume(clamped)
        updateUI { self.volume = clamped }
    }

    public func toggleMute() {
        let nextMuted = !isMuted
        UserDefaults.standard.set(nextMuted, forKey: "luma.isMuted")
        audioEngine.setMuted(nextMuted)
        updateUI { self.isMuted = nextMuted }
    }

    public func selectAudioTrack(id streamID: Int32) {
        guard let meta = metadata,
              let track = meta.audioTracks.first(where: { $0.id == streamID }) else { return }

        let wasPlaying = (state == .playing)
        let targetTime = clock.currentMediaTime()
        audioEngine.stop()
        audioDecoder.stop()
        let newEpoch = demuxer.selectStream(kind: .audio, streamIndex: streamID)
        if let stream = demuxer.streamPointer(at: streamID) {
            let outCh = audioEngine.resolvedOutputChannelCount(for: audioMixerState.channelMode, sourceAudioChannels: track.channels)
            audioEngine.applyMixerState(audioMixerState, targetGraphChannels: outCh)
            try? audioDecoder.configure(
                stream: stream,
                epoch: newEpoch,
                outputChannels: outCh,
                downmixSettings: audioMixerState.downmix
            )
            setActiveAudioEpoch(newEpoch)
            audioDecoder.start()
            performSeek(to: targetTime, tolerance: 0.04)
            if wasPlaying {
                audioEngine.start()
            }
            if let mediaURL = metadata?.url {
                let gen = bumpOpenGenerationForAuxiliaryTask()
                scheduleBackgroundWaveformScan(for: mediaURL, audioStreamIndex: streamID, generation: gen)
            }
            frameStateLock.lock()
            currentAudioCodecName = track.codecName.uppercased()
            frameStateLock.unlock()
            updateUI { self.selectedAudioTrackID = streamID }
        } else if wasPlaying {
            audioEngine.start()
        }
    }

    public func selectSubtitleTrack(id streamID: Int32) {
        cancelAISubtitles()
        subtitleEngine.clearExternal()
        if streamID < 0 {
            subtitleEngine.stopEmbeddedDecoder()
            _ = demuxer.selectStream(kind: .subtitle, streamIndex: -1)
            updateUI {
                self.selectedSubtitleTrackID = -1
                self.externalSubtitleURL = nil
                self.generatedSubtitleLabel = nil
                self.activeSubtitleCue = nil
                self.searchIndexRevision &+= 1
            }
            return
        }

        let targetTime = clock.currentMediaTime()
        subtitleEngine.stopEmbeddedDecoder()
        let newEpoch = demuxer.selectStream(kind: .subtitle, streamIndex: streamID)
        if let stream = demuxer.streamPointer(at: streamID) {
            try? subtitleEngine.configureEmbedded(stream: stream, epoch: newEpoch)
            subtitleEngine.startEmbeddedDecoder()
            performSeek(to: targetTime, tolerance: 0.04)
            updateUI {
                self.selectedSubtitleTrackID = streamID
                self.externalSubtitleURL = nil
                self.generatedSubtitleLabel = nil
                self.searchIndexRevision &+= 1
            }
        }
    }

    public func loadExternalSubtitle(url: URL) throws {
        cancelAISubtitles()
        try subtitleEngine.loadExternalFile(at: url)
        subtitleEngine.stopEmbeddedDecoder()
        _ = demuxer.selectStream(kind: .subtitle, streamIndex: -1)
        updateUI {
            self.externalSubtitleURL = url
            self.generatedSubtitleLabel = nil
            self.selectedSubtitleTrackID = -1
            self.searchIndexRevision &+= 1
        }
    }

    public var isEmbeddedSubtitleDecoderActive: Bool {
        subtitleEngine.isEmbeddedDecoderRunning
    }

    public var hasTranslatableTextSubtitles: Bool {
        if !subtitleEngine.currentTextCues().isEmpty {
            return true
        }
        guard selectedSubtitleTrackID >= 0,
              let track = metadata?.subtitleTracks.first(where: { $0.id == selectedSubtitleTrackID }) else {
            return false
        }
        let codec = track.codecName.lowercased()
        return !codec.contains("pgs") && !codec.contains("dvd") && !codec.contains("dvb")
    }

    public func cancelAISubtitles() {
        cancelAISubtitles(updatePublishedState: true, expectedGeneration: nil)
    }

    private func cancelAISubtitles(updatePublishedState: Bool, expectedGeneration: UInt64?) {
        aiTask?.cancel()
        aiTask = nil
        liveAILock.lock()
        liveStreamGeneration &+= 1
        liveAISourceLocale = nil
        liveAITargetLanguage = nil
        liveAIBilingualMode = false
        liveAILock.unlock()
        guard updatePublishedState else { return }
        onLiveAICancelled?()
        updateUI {
            if let expectedGeneration, !self.isCurrentOpenGeneration(expectedGeneration) {
                return
            }
            self.isLiveAIActive = false
            self.aiSubtitleProgress = nil
        }
    }

    public func currentLiveMediaTime() -> TimeInterval {
        clock.currentMediaTime()
    }

    public func configureLiveAIMetadata(
        speechLocaleID: String,
        targetLanguage: String?,
        bilingualMode: Bool = false,
        saveSRT: Bool,
        startSeconds: TimeInterval
    ) -> UInt64 {
        liveAILock.lock()
        liveStreamGeneration &+= 1
        let gen = liveStreamGeneration
        liveAISourceLocale = speechLocaleID
        liveAITargetLanguage = targetLanguage
        liveAIBilingualMode = bilingualMode
        liveAISaveSRT = saveSRT
        liveStreamRangeStart = startSeconds
        liveStreamLatestPTS = startSeconds
        liveAILock.unlock()

        updateUI {
            self.isLiveAIActive = true
            self.aiSubtitleError = nil
        }
        return gen
    }

    public func isCurrentLiveGeneration(_ generation: UInt64) -> Bool {
        liveAILock.lock()
        defer { liveAILock.unlock() }
        return liveStreamGeneration == generation
    }

    public func updateLiveAIProgress(latestPTS: TimeInterval) {
        liveAILock.lock()
        if latestPTS > liveStreamLatestPTS {
            liveStreamLatestPTS = latestPTS
        }
        liveAILock.unlock()
    }

    public func applyLiveSubtitleUpdate(
        finalized: [SubtitleCue],
        volatile: [SubtitleCue],
        label: String,
        generation: UInt64
    ) {
        guard isCurrentLiveGeneration(generation) else { return }
        subtitleEngine.setGeneratedCues(finalized, volatile: volatile)

        if let maxEnd = finalized.last?.endTime ?? volatile.last?.endTime {
            updateLiveAIProgress(latestPTS: maxEnd)
        }

        let nowPTS = clock.currentMediaTime()
        let activeNow = subtitleEngine.activeCue(at: nowPTS, delay: subtitleDelay)
        if state != .playing, let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }

        updateUI {
            self.selectedSubtitleTrackID = -1
            self.externalSubtitleURL = nil
            self.generatedSubtitleLabel = label
            self.activeSubtitleCue = activeNow
        }
    }

    /// Starts real-time streaming AI subtitles directly from the current playback timestamp (or `startSeconds`).
    public func startLiveAISubtitles(
        speechLocaleID: String,
        startSeconds: TimeInterval? = nil,
        saveSRT: Bool = true,
        onCompleted: (@Sendable (Result<String, Error>) -> Void)? = nil
    ) {
        guard let meta = metadata else { return }
        let mediaURL = meta.url
        let audioIdx = selectedAudioTrackID
        let resolvedStart = max(0.0, startSeconds ?? (clock.currentMediaTime() - 0.5))

        aiTask?.cancel()
        aiTask = nil

        let gen = configureLiveAIMetadata(
            speechLocaleID: speechLocaleID,
            targetLanguage: nil,
            saveSRT: saveSRT,
            startSeconds: resolvedStart
        )
        let localized = Locale.current.localizedString(forIdentifier: speechLocaleID) ?? speechLocaleID
        let labelText = "Live Subtitles (\(localized))"

        updateUI {
            self.aiSubtitleProgress = SubtitleAIProgress(stage: "Creating live subtitles…", fraction: nil)
            self.generatedSubtitleLabel = labelText
        }

        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let strongSelf = self else { return }
            var finalized: [SubtitleCue] = []
            do {
                let stream = SubtitleAIService.liveSubtitleStream(
                    from: mediaURL,
                    audioStreamIndex: audioIdx,
                    startSeconds: resolvedStart,
                    localeIdentifier: speechLocaleID,
                    maxAheadSeconds: { [weak strongSelf] in
                        guard let s = strongSelf else { return nil }
                        return s.clock.currentMediaTime() + 25.0
                    }
                )

                for try await event in stream {
                    try Task.checkCancellation()
                    guard strongSelf.isCurrentLiveGeneration(gen) else { break }

                    switch event {
                    case .volatile(let vCue):
                        strongSelf.applyLiveSubtitleUpdate(
                            finalized: finalized,
                            volatile: [vCue],
                            label: labelText,
                            generation: gen
                        )
                    case .finalized(let newCues):
                        finalized.append(contentsOf: newCues)
                        strongSelf.applyLiveSubtitleUpdate(
                            finalized: finalized,
                            volatile: [],
                            label: labelText,
                            generation: gen
                        )
                    }
                }

                guard strongSelf.isCurrentLiveGeneration(gen) else { return }
                var savedURL: URL?
                if saveSRT && !finalized.isEmpty {
                    savedURL = SubtitleAIService.saveSRT(cues: finalized, nextTo: mediaURL, languageCode: speechLocaleID)
                }
                let finalURL = savedURL
                strongSelf.updateUI {
                    strongSelf.isLiveAIActive = false
                    strongSelf.aiSubtitleProgress = nil
                    if let finalURL {
                        strongSelf.externalSubtitleURL = finalURL
                        strongSelf.refreshDiscoveredExternalSubtitles(for: mediaURL)
                    }
                    onCompleted?(.success(labelText))
                }
            } catch is CancellationError {
                // Handled by cancelAISubtitles() or seek restart
            } catch {
                guard strongSelf.isCurrentLiveGeneration(gen) else { return }
                let err = error
                strongSelf.updateUI {
                    strongSelf.isLiveAIActive = false
                    strongSelf.aiSubtitleProgress = nil
                    strongSelf.aiSubtitleError = err.localizedDescription
                    onCompleted?(.failure(err))
                }
            }
        }
        aiTask = task
    }

    private func handleSeekForLiveAI(targetPTS: TimeInterval) {
        liveAILock.lock()
        let locale = liveAISourceLocale
        let targetLang = liveAITargetLanguage
        let bilingual = liveAIBilingualMode
        let saveSRT = liveAISaveSRT
        let rangeStart = liveStreamRangeStart
        let latestPTS = liveStreamLatestPTS
        liveAILock.unlock()

        guard let locale, isLiveAIActive else { return }
        if targetPTS < rangeStart - 1.0 || targetPTS > latestPTS + 2.0 {
            let newStart = max(0.0, targetPTS - 0.5)
            if targetLang == nil {
                startLiveAISubtitles(speechLocaleID: locale, startSeconds: newStart, saveSRT: saveSRT)
            } else {
                onLiveAISeekRestartRequested?(locale, targetLang, bilingual, saveSRT, newStart)
            }
        }
    }

    public func setAIProgress(_ progress: SubtitleAIProgress?) {
        updateUI {
            self.aiSubtitleProgress = progress
        }
    }

    public func finishLiveAI() {
        liveAILock.lock()
        liveAISourceLocale = nil
        liveAITargetLanguage = nil
        liveAIBilingualMode = false
        liveAILock.unlock()
        updateUI {
            self.isLiveAIActive = false
            self.aiSubtitleProgress = nil
        }
    }

    public func extractAndTranscribeCues(speechLocaleID: String) async throws -> [SubtitleCue] {
        guard let meta = metadata else { throw SubtitleAIError.emptyTranscription }
        let mediaURL = meta.url
        let audioIdx = selectedAudioTrackID
        let engine = subtitleEngine

        updateUI {
            self.aiSubtitleError = nil
            self.aiSubtitleProgress = SubtitleAIProgress(stage: "Reading sound track…", fraction: 0.0)
        }

        let extracted = try AudioTrackExtractor.extractMono16kAudio(
            from: mediaURL,
            preferredStreamIndex: audioIdx
        ) { [weak self] pct in
            guard let strongSelf = self else { return }
            strongSelf.updateUI {
                strongSelf.aiSubtitleProgress = SubtitleAIProgress(stage: "Reading sound track…", fraction: pct)
            }
        }
        defer { try? FileManager.default.removeItem(at: extracted) }

        try Task.checkCancellation()
        updateUI {
            self.aiSubtitleProgress = SubtitleAIProgress(stage: "Listening & writing subtitles…", fraction: nil)
        }

        return try await SubtitleAIService.transcribeAudioFile(
            at: extracted,
            localeIdentifier: speechLocaleID
        ) { [weak self] partialCues in
            engine.setGeneratedCues(partialCues)
            guard let strongSelf = self else { return }
            strongSelf.updateUI {
                strongSelf.selectedSubtitleTrackID = -1
                strongSelf.externalSubtitleURL = nil
                let locName = Locale.current.localizedString(forIdentifier: speechLocaleID) ?? speechLocaleID
                strongSelf.generatedSubtitleLabel = "Generated (\(locName))"
            }
        }
    }

    public func prepareSourceCuesForTranslation() async throws -> [SubtitleCue] {
        guard let meta = metadata else { throw SubtitleAIError.emptyTranscription }
        let mediaURL = meta.url
        let subIdx = selectedSubtitleTrackID
        let existingCues = subtitleEngine.currentTextCues()

        updateUI {
            self.aiSubtitleError = nil
            self.aiSubtitleProgress = SubtitleAIProgress(stage: "Preparing subtitles…", fraction: nil)
        }

        let sourceCues = existingCues.isEmpty
            ? SubtitleEngine.extractAllTextCues(from: mediaURL, streamIndex: subIdx)
            : existingCues
        guard !sourceCues.isEmpty else {
            throw SubtitleAIError.emptyTranscription
        }
        return sourceCues
    }

    public func applyGeneratedOrTranslatedCues(
        _ cues: [SubtitleCue],
        languageCode: String,
        isTranslation: Bool,
        saveSRT: Bool
    ) -> String {
        subtitleEngine.setGeneratedCues(cues)
        var savedURL: URL?
        if saveSRT, let mediaURL = metadata?.url {
            savedURL = SubtitleAIService.saveSRT(cues: cues, nextTo: mediaURL, languageCode: languageCode)
        }
        let localizedName = Locale.current.localizedString(forIdentifier: languageCode) ?? languageCode
        let labelText = isTranslation ? "Translated (\(localizedName))" : "Generated (\(localizedName))"
        let finalURL = savedURL
        let mediaURL = metadata?.url
        updateUI {
            self.selectedSubtitleTrackID = -1
            self.externalSubtitleURL = finalURL
            self.generatedSubtitleLabel = labelText
            self.aiSubtitleProgress = nil
            self.searchIndexRevision &+= 1
            if let mediaURL {
                self.refreshDiscoveredExternalSubtitles(for: mediaURL)
            }
        }
        return labelText
    }

    public func generateAISubtitles(
        speechLocaleID: String,
        translateTo targetLanguageID: String? = nil,
        saveSRT: Bool = true,
        onCompleted: (@Sendable (Result<String, Error>) -> Void)? = nil
    ) {
        cancelAISubtitles()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.performGenerateAISubtitles(
                speechLocaleID: speechLocaleID,
                translateTo: targetLanguageID,
                saveSRT: saveSRT,
                translationSession: nil,
                onCompleted: onCompleted
            )
        }
        aiTask = task
    }

    public func performGenerateAISubtitles(
        speechLocaleID: String,
        translateTo targetLanguageID: String? = nil,
        saveSRT: Bool = true,
        translationSession: AnyObject? = nil,
        onCompleted: (@Sendable (Result<String, Error>) -> Void)? = nil
    ) async {
        guard let meta = metadata else { return }
        let mediaURL = meta.url
        let audioIdx = selectedAudioTrackID
        let localeObj = Locale(identifier: speechLocaleID)
        let sourceLangCode = localeObj.language.languageCode?.identifier ?? "en"

        updateUI {
            self.aiSubtitleError = nil
            self.aiSubtitleProgress = SubtitleAIProgress(stage: "Reading sound track…", fraction: 0.0)
        }

        let engine = subtitleEngine
        var tempAudioURL: URL?
        defer {
            if let tempAudioURL {
                try? FileManager.default.removeItem(at: tempAudioURL)
            }
        }

        do {
            let extracted = try AudioTrackExtractor.extractMono16kAudio(
                from: mediaURL,
                preferredStreamIndex: audioIdx
            ) { [weak self] pct in
                guard let strongSelf = self else { return }
                strongSelf.updateUI {
                    strongSelf.aiSubtitleProgress = SubtitleAIProgress(stage: "Reading sound track…", fraction: pct)
                }
            }
            tempAudioURL = extracted
            try Task.checkCancellation()

            updateUI {
                self.aiSubtitleProgress = SubtitleAIProgress(stage: "Listening & writing subtitles…", fraction: nil)
            }

            let transcribedCues = try await SubtitleAIService.transcribeAudioFile(
                at: extracted,
                localeIdentifier: speechLocaleID
            ) { [weak self] partialCues in
                engine.setGeneratedCues(partialCues)
                guard let strongSelf = self else { return }
                strongSelf.updateUI {
                    strongSelf.selectedSubtitleTrackID = -1
                    strongSelf.externalSubtitleURL = nil
                    let locName = Locale.current.localizedString(forIdentifier: speechLocaleID) ?? speechLocaleID
                    strongSelf.generatedSubtitleLabel = "Generated (\(locName))"
                }
            }

            try Task.checkCancellation()

            var finalCues = transcribedCues
            var finalLang = speechLocaleID
            var labelText = "Generated (\(Locale.current.localizedString(forIdentifier: speechLocaleID) ?? speechLocaleID))"

            if let targetLang = targetLanguageID,
               !targetLang.isEmpty,
               Locale.Language(identifier: sourceLangCode).minimalIdentifier != Locale.Language(identifier: targetLang).minimalIdentifier {
                updateUI {
                    self.aiSubtitleProgress = SubtitleAIProgress(stage: "Translating subtitles…", fraction: 0.0)
                }
                finalCues = try await SubtitleAIService.translateCues(
                    transcribedCues,
                    from: sourceLangCode,
                    to: targetLang,
                    existingSession: translationSession
                ) { [weak self] pct in
                    guard let strongSelf = self else { return }
                    strongSelf.updateUI {
                        strongSelf.aiSubtitleProgress = SubtitleAIProgress(stage: "Translating subtitles…", fraction: pct)
                    }
                }
                finalLang = targetLang
                labelText = "Generated (\(Locale.current.localizedString(forIdentifier: targetLang) ?? targetLang))"
            }

            engine.setGeneratedCues(finalCues)
            var savedURL: URL?
            if saveSRT {
                savedURL = SubtitleAIService.saveSRT(cues: finalCues, nextTo: mediaURL, languageCode: finalLang)
            }

            let resolvedURL = savedURL
            let resolvedLabel = labelText
            updateUI {
                self.selectedSubtitleTrackID = -1
                self.externalSubtitleURL = resolvedURL
                self.generatedSubtitleLabel = resolvedLabel
                self.aiSubtitleProgress = nil
                self.refreshDiscoveredExternalSubtitles(for: mediaURL)
                onCompleted?(.success(resolvedLabel))
            }
        } catch is CancellationError {
            updateUI {
                self.aiSubtitleProgress = nil
            }
        } catch {
            let err = error
            updateUI {
                self.aiSubtitleProgress = nil
                self.aiSubtitleError = err.localizedDescription
                onCompleted?(.failure(err))
            }
        }
    }

    public func translateActiveSubtitles(
        to targetLanguageID: String,
        sourceLanguageID: String? = nil,
        saveSRT: Bool = true,
        bilingualMode: Bool = false,
        onCompleted: (@Sendable (Result<String, Error>) -> Void)? = nil
    ) {
        cancelAISubtitles()
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.performTranslateActiveSubtitles(
                to: targetLanguageID,
                sourceLanguageID: sourceLanguageID,
                saveSRT: saveSRT,
                bilingualMode: bilingualMode,
                translationSession: nil,
                onCompleted: onCompleted
            )
        }
        aiTask = task
    }

    public func performTranslateActiveSubtitles(
        to targetLanguageID: String,
        sourceLanguageID: String? = nil,
        saveSRT: Bool = true,
        bilingualMode: Bool = false,
        translationSession: AnyObject? = nil,
        onCompleted: (@Sendable (Result<String, Error>) -> Void)? = nil
    ) async {
        guard let meta = metadata else { return }
        let mediaURL = meta.url
        let subIdx = selectedSubtitleTrackID
        let existingCues = subtitleEngine.currentTextCues()

        let inferredSource = sourceLanguageID
            ?? meta.subtitleTracks.first(where: { $0.id == subIdx })?.language
            ?? "en"

        updateUI {
            self.aiSubtitleError = nil
            self.aiSubtitleProgress = SubtitleAIProgress(stage: "Preparing subtitles…", fraction: nil)
        }

        let engine = subtitleEngine
        do {
            let sourceCues: [SubtitleCue]
            if !existingCues.isEmpty {
                sourceCues = existingCues
            } else {
                sourceCues = SubtitleEngine.extractAllTextCues(from: mediaURL, streamIndex: subIdx)
            }

            guard !sourceCues.isEmpty else {
                throw SubtitleAIError.emptyTranscription
            }

            updateUI {
                self.aiSubtitleProgress = SubtitleAIProgress(stage: "Translating subtitles…", fraction: 0.0)
            }

            let translated = try await SubtitleAIService.translateCues(
                sourceCues,
                from: inferredSource,
                to: targetLanguageID,
                existingSession: translationSession
            ) { [weak self] pct in
                guard let strongSelf = self else { return }
                strongSelf.updateUI {
                    strongSelf.aiSubtitleProgress = SubtitleAIProgress(stage: "Translating subtitles…", fraction: pct)
                }
            }

            let targetLocaleName = Locale.current.localizedString(forIdentifier: targetLanguageID) ?? targetLanguageID
            if bilingualMode {
                engine.setSecondaryCues(translated)
                let savedURL = saveSRT
                    ? SubtitleAIService.saveBilingualSRT(primary: sourceCues, secondary: translated, nextTo: mediaURL, languageCode: targetLanguageID)
                    : nil
                let labelText = "Two Languages (+\(targetLocaleName))"
                updateUI {
                    self.selectedSecondarySubtitleTrackID = -1
                    self.secondaryExternalSubtitleURL = savedURL
                    self.secondaryGeneratedLabel = labelText
                    self.aiSubtitleProgress = nil
                    self.refreshDiscoveredExternalSubtitles(for: mediaURL)
                    onCompleted?(.success(labelText))
                }
            } else {
                engine.setGeneratedCues(translated)
                let savedURL = saveSRT
                    ? SubtitleAIService.saveSRT(cues: translated, nextTo: mediaURL, languageCode: targetLanguageID)
                    : nil
                let labelText = "Translated (\(targetLocaleName))"

                updateUI {
                    self.selectedSubtitleTrackID = -1
                    self.externalSubtitleURL = savedURL
                    self.generatedSubtitleLabel = labelText
                    self.aiSubtitleProgress = nil
                    self.refreshDiscoveredExternalSubtitles(for: mediaURL)
                    onCompleted?(.success(labelText))
                }
            }
        } catch is CancellationError {
            updateUI {
                self.aiSubtitleProgress = nil
            }
        } catch {
            let err = error
            updateUI {
                self.aiSubtitleProgress = nil
                self.aiSubtitleError = err.localizedDescription
                onCompleted?(.failure(err))
            }
        }
    }

    public func setScalingMode(_ mode: VideoScalingMode) {
        updateUI { self.scalingMode = mode }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func setAspectRatioMode(_ mode: VideoAspectRatioMode) {
        updateUI { self.aspectRatioMode = mode }
        persistPlaybackProgress()
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    @discardableResult
    public func cycleAspectRatioMode() -> VideoAspectRatioMode {
        let all = VideoAspectRatioMode.allCases
        let next: VideoAspectRatioMode
        if let idx = all.firstIndex(of: aspectRatioMode) {
            next = all[(idx + 1) % all.count]
        } else {
            next = .original
        }
        setAspectRatioMode(next)
        return next
    }

    public func setSubtitleScale(_ scale: Float) {
        let clamped = max(0.7, min(1.6, scale))
        updateUI { self.subtitleScale = clamped }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func setSubtitleFontStyle(_ style: SubtitleFontStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: "luma.subtitleFontStyle")
        updateUI { self.subtitleFontStyle = style }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func setSubtitleBackgroundStyle(_ style: SubtitleBackgroundStyle) {
        UserDefaults.standard.set(style.rawValue, forKey: "luma.subtitleBackgroundStyle")
        updateUI { self.subtitleBackgroundStyle = style }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func adjustSubtitleDelay(_ deltaSeconds: TimeInterval) {
        updateUI { self.subtitleDelay += deltaSeconds }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func resetSubtitleDelay() {
        updateUI { self.subtitleDelay = 0.0 }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func jumpToChapter(_ chapter: ChapterInfo) {
        seek(to: chapter.startTime)
    }

    public func nextChapter() {
        guard let chapters = metadata?.chapters, !chapters.isEmpty else { return }
        let t = clock.currentMediaTime()
        if let next = chapters.first(where: { $0.startTime > t + 0.2 }) {
            seek(to: next.startTime)
        }
    }

    public func previousChapter() {
        guard let chapters = metadata?.chapters, !chapters.isEmpty else { return }
        let t = clock.currentMediaTime()
        if let prev = chapters.last(where: { $0.startTime < t - 2.0 }) {
            seek(to: prev.startTime)
        } else if let first = chapters.first {
            seek(to: first.startTime)
        }
    }

    public func chapter(at time: TimeInterval) -> ChapterInfo? {
        guard let chapters = metadata?.chapters else { return nil }
        return chapter(at: time, in: chapters)
    }

    public func requestHoverThumbnail(
        at seconds: TimeInterval,
        completion: @escaping @Sendable (TimeInterval, NSImage?) -> Void
    ) {
        guard getStreamPresence().hasVideo else {
            completion(seconds, nil)
            return
        }
        thumbnailGenerator.requestThumbnail(at: seconds, coalesce: true, completion: completion)
    }

    public func requestSearchThumbnail(
        at seconds: TimeInterval,
        completion: @escaping @Sendable (TimeInterval, NSImage?) -> Void
    ) {
        guard getStreamPresence().hasVideo else {
            completion(seconds, nil)
            return
        }
        thumbnailGenerator.requestThumbnail(at: seconds, coalesce: false, completion: completion)
    }

    public func updateDisplayEDRHeadroom(_ headroom: Float) {
        let clamped = max(1.0, headroom)
        frameStateLock.lock()
        if abs(currentEDRHeadroom - clamped) > 0.01 {
            currentEDRHeadroom = clamped
        }
        frameStateLock.unlock()
    }

    /// Called on every display link tick by MetalVideoView to pick the exact frame to present.
    public func frameForPresentation(atHostTime hostTime: CFTimeInterval) -> DecodedVideoFrame? {
        frameStateLock.lock()
        let hasVideo = hasVideoStream
        let hasAudio = hasAudioStream
        let audioEpoch = activeAudioEpoch
        let delay = engineAudioDelay
        let mediaDuration = engineDuration
        let isPlaying = engineIsPlaying
        frameStateLock.unlock()

        guard hasVideo else { return nil }

        if clock.isPaused {
            if getLastPresentedFrame() == nil, let initial = videoDecoder.frameQueue.popIfAvailable() {
                setLastPresentedFrame(initial)
            }
            return getLastPresentedFrame()
        }

        if hasAudio, let audioPTS = audioEngine.currentAudioClockPTS(expectedEpoch: audioEpoch) {
            clock.syncToAudioClock(audioPTS: audioPTS + delay, hostTime: CACurrentMediaTime())
        }

        let targetPTS = clock.currentMediaTime(atHostTime: hostTime)

        _ = evaluateABLoop(targetPTS: targetPTS, hostTime: hostTime)

        var frameToShow = getLastPresentedFrame()
        var newestPresentedFrame: DecodedVideoFrame?
        var newlyDroppedFrames: UInt64 = 0
        var latestSyncOffsetMs: Double?

        while let candidate = videoDecoder.frameQueue.peek() {
            let delta = candidate.pts - targetPTS
            if delta > 0.012 {
                // Next frame belongs in the future; hold current frame.
                break
            }

            guard let popped = videoDecoder.frameQueue.popIfAvailable() else { break }

            // Drop overdue frame if another frame is already queued and closer/current.
            if delta < -0.045, let nextAfter = videoDecoder.frameQueue.peek(), nextAfter.pts <= targetPTS + 0.012 {
                newlyDroppedFrames &+= 1
                continue
            }

            frameToShow = popped
            newestPresentedFrame = popped
            latestSyncOffsetMs = (popped.pts - targetPTS) * 1000.0
        }

        if newlyDroppedFrames > 0 || newestPresentedFrame != nil || latestSyncOffsetMs != nil {
            frameStateLock.lock()
            droppedFrameCount &+= newlyDroppedFrames
            if let newestPresentedFrame {
                lastPresentedFrame = newestPresentedFrame
                presentedFrameCounter += 1
                let elapsed = hostTime - fpsWindowStart
                if elapsed >= 0.5 {
                    measuredRenderedFPS = Double(presentedFrameCounter) / elapsed
                    presentedFrameCounter = 0
                    fpsWindowStart = hostTime
                }
            }
            if let latestSyncOffsetMs {
                lastAVSyncOffsetMs = latestSyncOffsetMs
            }
            frameStateLock.unlock()
        }

        if isPlaying && videoDecoder.frameQueue.reachedEOF {
            let audioDrained = !hasAudio ||
                (demuxer.audioPacketQueue.reachedEOF &&
                 audioDecoder.reachedEOF &&
                 audioRingBuffer.availableToReadFrames == 0)
            if audioDrained && (mediaDuration <= 0 || targetPTS >= mediaDuration - 0.15) {
                var shouldFinalize = false
                frameStateLock.lock()
                if engineIsPlaying {
                    engineIsPlaying = false
                    shouldFinalize = true
                }
                frameStateLock.unlock()

                if shouldFinalize {
                    clock.setPaused(true, hostTime: hostTime)
                    audioEngine.pause()
                    updateSleepAssertion(preventSleep: false)
                    let endedCallback = onPlaybackEnded
                    updateUI {
                        self.state = .ended
                        if self.duration > 0 { self.currentTime = self.duration }
                        endedCallback?()
                    }
                }
            }
        }

        if videoEnhancements.autoCropBlackBars, let activeFrame = frameToShow {
            let crop = blackBarTracker.updateIfNeeded(frame: activeFrame)
            if crop != autoCropRect {
                updateUI { self.autoCropRect = crop }
            }
        }
        return frameToShow
    }

    public func currentSubtitleCueForRender() -> SubtitleCue? {
        let t = clock.currentMediaTime()
        return subtitleEngine.activeCue(at: t, delay: subtitleDelay)
    }

    public func currentSecondarySubtitleCueForRender() -> SubtitleCue? {
        let t = clock.currentMediaTime()
        return subtitleEngine.activeSecondaryCue(at: t, delay: subtitleDelay)
    }

    private func startUITimer(expectedGeneration: UInt64? = nil) {
        let work: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            if let expectedGeneration, !self.isCurrentOpenGeneration(expectedGeneration) {
                return
            }
            self.timerLock.lock()
            let existing = self.uiRefreshTimer
            self.uiRefreshTimer = nil
            self.timerLock.unlock()
            existing?.invalidate()

            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
                self?.refreshUIState()
            }
            RunLoop.main.add(timer, forMode: .common)
            self.timerLock.lock()
            self.uiRefreshTimer = timer
            self.timerLock.unlock()
        }
        if Thread.isMainThread {
            work()
        } else {
            DispatchQueue.main.async(execute: work)
        }
    }

    private func stopUITimer() {
        timerLock.lock()
        let timer = uiRefreshTimer
        uiRefreshTimer = nil
        timerLock.unlock()

        guard let timer else { return }
        if Thread.isMainThread {
            timer.invalidate()
        } else {
            let box = UncheckedSendableBox(timer)
            DispatchQueue.main.async {
                box.value.invalidate()
            }
        }
    }

    private func evaluateABLoop(targetPTS: TimeInterval, hostTime: CFTimeInterval) -> Bool {
        frameStateLock.lock()
        guard let a = engineLoopStart, let b = engineLoopEnd, targetPTS >= b else {
            frameStateLock.unlock()
            return false
        }
        let shouldSeek = (hostTime - lastLoopSeekHostTime) > 0.35
        if shouldSeek {
            lastLoopSeekHostTime = hostTime
        }
        frameStateLock.unlock()
        guard shouldSeek else { return false }

        if Thread.isMainThread {
            seek(to: a)
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.seek(to: a)
            }
        }
        return true
    }

    private func tickAudioOnlyPlayback() {
        let hostTime = CACurrentMediaTime()
        frameStateLock.lock()
        let epoch = activeAudioEpoch
        let delay = engineAudioDelay
        frameStateLock.unlock()
        if let audioPTS = audioEngine.currentAudioClockPTS(expectedEpoch: epoch) {
            clock.syncToAudioClock(audioPTS: audioPTS + delay, hostTime: hostTime)
        }

        let targetPTS = clock.currentMediaTime(atHostTime: hostTime)
        if evaluateABLoop(targetPTS: targetPTS, hostTime: hostTime) {
            return
        }

        if demuxer.audioPacketQueue.reachedEOF &&
           audioDecoder.reachedEOF &&
           audioRingBuffer.availableToReadFrames == 0 {
            setEnginePlaying(false)
            clock.setPaused(true, hostTime: hostTime)
            audioEngine.pause()
            updateSleepAssertion(preventSleep: false)
            let endedCallback = onPlaybackEnded
            updateUI {
                self.state = .ended
                if self.duration > 0 { self.currentTime = self.duration }
                endedCallback?()
            }
        }
    }

    private func refreshUIState() {
        let (hasVideo, hasAudio) = getStreamPresence()
        if !hasVideo && hasAudio && state == .playing {
            tickAudioOnlyPlayback()
            if state == .ended {
                return
            }
        }

        let nowHost = CACurrentMediaTime()
        let nowPTS = clock.currentMediaTime()
        let cue = subtitleEngine.activeCue(at: nowPTS, delay: subtitleDelay)
        let secondaryCue = subtitleEngine.activeSecondaryCue(at: nowPTS, delay: subtitleDelay)

        let bitrateElapsed = max(0.05, nowHost - lastBitrateSampleTime)
        if bitrateElapsed >= 0.35 {
            let bytes = demuxer.consumeRecentVideoBytes()
            let mbps = (Double(bytes) * 8.0 / 1_000_000.0) / bitrateElapsed
            currentBitrateMbps = mbps
            bitrateSamplesMbps.append(mbps)
            if bitrateSamplesMbps.count > 36 {
                bitrateSamplesMbps.removeFirst(bitrateSamplesMbps.count - 36)
            }
            lastBitrateSampleTime = nowHost
        }

        frameStateLock.lock()
        let frame = lastPresentedFrame
        let videoCodec = currentVideoCodecName
        let audioCodec = currentAudioCodecName
        let sourceFPS = currentSourceFPS
        let renderedFPS = measuredRenderedFPS
        let droppedFrames = droppedFrameCount
        let edrHeadroom = currentEDRHeadroom
        let syncOffsetMs = lastAVSyncOffsetMs
        frameStateLock.unlock()

        let doviBadge = frame?.colorInfo.dovi.flatMap { d -> String? in
            if d.profile > 0 { return "Dolby Vision" }
            if d.hasHDR10Plus { return "HDR10+" }
            return nil
        }
        let chapterNow = metadata.flatMap { chapter(at: nowPTS, in: $0.chapters) }
        let newStats = PlaybackStats(
            videoCodec: videoCodec,
            audioCodec: audioCodec,
            isHardwareDecode: frame?.isHardware ?? videoDecoder.usingHardwareDecode,
            width: frame?.width ?? metadata?.videoTracks.first?.width ?? 0,
            height: frame?.height ?? metadata?.videoTracks.first?.height ?? 0,
            sourceFPS: sourceFPS,
            renderedFPS: renderedFPS,
            droppedFrames: droppedFrames,
            bitDepth: frame?.bitDepth ?? 8,
            colorDescription: frame?.colorInfo.summaryLabel ?? "Standard (SDR)",
            isHDR: frame?.colorInfo.isHDR ?? false,
            edrHeadroom: edrHeadroom,
            avSyncOffsetMs: syncOffsetMs,
            doviProfileLabel: doviBadge,
            bitrateMbps: currentBitrateMbps,
            bitrateHistoryMbps: bitrateSamplesMbps
        )

        let clampedTime = duration > 0 ? min(duration, nowPTS) : nowPTS
        if abs(currentTime - clampedTime) >= 0.04 || (clampedTime == 0 && currentTime != 0) {
            currentTime = clampedTime
        }
        if activeSubtitleCue != cue {
            activeSubtitleCue = cue
        }
        if activeSecondarySubtitleCue != secondaryCue {
            activeSecondarySubtitleCue = secondaryCue
        }
        if currentChapter != chapterNow {
            currentChapter = chapterNow
        }
        if stats != newStats {
            stats = newStats
        }

        evaluateSmartSilenceAndIntro(at: nowPTS)

        if state == .playing, (nowHost - lastHistorySaveTime) >= 5.0 {
            lastHistorySaveTime = nowHost
            persistPlaybackProgress()
        }
    }

    internal func performSeek(to targetSeconds: TimeInterval, tolerance: TimeInterval) {
        _ = demuxer.requestSeek(to: targetSeconds) { [weak self] committedTarget, newEpoch in
            guard let self else { return }
            self.setActiveAudioEpoch(newEpoch)
            self.videoDecoder.flushForSeek(newEpoch: newEpoch, discardUntil: committedTarget, tolerance: tolerance)
            self.audioDecoder.flushForSeek(newEpoch: newEpoch, discardUntil: committedTarget)
            self.audioEngine.resetForSeek()
            self.subtitleEngine.flushForSeek(newEpoch: newEpoch)
        }
    }

    private func bumpOpenGeneration() -> UInt64 {
        frameStateLock.lock()
        openGeneration &+= 1
        let gen = openGeneration
        frameStateLock.unlock()
        return gen
    }

    internal func bumpOpenGenerationForAuxiliaryTask() -> UInt64 {
        frameStateLock.lock()
        let gen = openGeneration
        frameStateLock.unlock()
        return gen
    }

    internal func isCurrentOpenGeneration(_ gen: UInt64) -> Bool {
        frameStateLock.lock()
        let matches = (openGeneration == gen)
        frameStateLock.unlock()
        return matches
    }

    private func getActiveAudioEpoch() -> UInt64 {
        frameStateLock.lock()
        let epoch = activeAudioEpoch
        frameStateLock.unlock()
        return epoch
    }

    private func setActiveAudioEpoch(_ epoch: UInt64) {
        frameStateLock.lock()
        activeAudioEpoch = epoch
        frameStateLock.unlock()
    }

    private func getStreamPresence() -> (hasVideo: Bool, hasAudio: Bool) {
        frameStateLock.lock()
        let result = (hasVideoStream, hasAudioStream)
        frameStateLock.unlock()
        return result
    }

    private func setStreamPresence(hasVideo: Bool, hasAudio: Bool) {
        frameStateLock.lock()
        hasVideoStream = hasVideo
        hasAudioStream = hasAudio
        frameStateLock.unlock()
    }

    private func persistPlaybackProgress() {
        guard let meta = metadata else { return }
        let pos = clock.currentMediaTime()
        historyStore.saveProgress(
            for: meta.url,
            position: pos,
            duration: meta.duration,
            audioTrackID: selectedAudioTrackID,
            subtitleTrackID: selectedSubtitleTrackID,
            scalingMode: scalingMode,
            aspectRatio: aspectRatioMode,
            flushImmediately: false
        )
    }

    private func chapter(at time: TimeInterval, in chapters: [ChapterInfo]) -> ChapterInfo? {
        chapters.last(where: { time >= $0.startTime })
    }

    @discardableResult
    private func loadMatchingDirectExternalSubtitle(for videoURL: URL, generation: UInt64) -> Bool {
        guard videoURL.isFileURL else { return false }

        let baseURL = videoURL.deletingPathExtension()
        let preferred = [
            baseURL.appendingPathExtension("srt"),
            baseURL.appendingPathExtension("vtt"),
            baseURL.appendingPathExtension("en.srt"),
            baseURL.appendingPathExtension("en.vtt")
        ]
        for candidate in preferred where FileManager.default.fileExists(atPath: candidate.path) {
            if (try? subtitleEngine.loadExternalFile(at: candidate)) != nil {
                updateUI {
                    guard self.isCurrentOpenGeneration(generation) else { return }
                    self.externalSubtitleURL = candidate
                }
                return true
            }
        }
        return false
    }

    private func scheduleAsyncExternalSubtitleDiscovery(for videoURL: URL, generation: UInt64) {
        guard videoURL.isFileURL else {
            updateUI { self.externalSubtitleTracks = [] }
            return
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self, self.isCurrentOpenGeneration(generation) else { return }
            let discovered = self.discoverExternalSubtitles(for: videoURL)
            guard self.isCurrentOpenGeneration(generation) else { return }
            self.updateUI {
                guard self.isCurrentOpenGeneration(generation) else { return }
                self.externalSubtitleTracks = discovered
            }
        }
    }

    internal func refreshDiscoveredExternalSubtitles(for videoURL: URL) {
        externalSubtitleTracks = discoverExternalSubtitles(for: videoURL)
    }

    private func discoverExternalSubtitles(for videoURL: URL) -> [ExternalSubtitleOption] {
        guard videoURL.isFileURL else { return [] }
        let dir = videoURL.deletingLastPathComponent()
        let stem = videoURL.deletingPathExtension().lastPathComponent
        let searchDirs = [
            dir,
            dir.appendingPathComponent("Subs", isDirectory: true),
            dir.appendingPathComponent("Subtitles", isDirectory: true)
        ]

        var options: [ExternalSubtitleOption] = []
        var seenPaths = Set<String>()
        let subExts: Set<String> = ["srt", "vtt", "ass", "ssa"]

        for folder in searchDirs {
            let files = (try? FileManager.default.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []

            for file in files {
                let ext = file.pathExtension.lowercased()
                guard subExts.contains(ext) else { continue }
                let fileName = file.deletingPathExtension().lastPathComponent
                let matchesStem = (fileName == stem) || fileName.hasPrefix(stem + ".") || folder != dir
                guard matchesStem else { continue }

                let stdPath = file.standardizedFileURL.path
                if seenPaths.contains(stdPath) { continue }
                seenPaths.insert(stdPath)

                let label: String
                if fileName == stem {
                    label = "Default (\(ext.uppercased()))"
                } else if fileName.hasPrefix(stem + ".") {
                    let suffix = String(fileName.dropFirst(stem.count + 1))
                    let localized = Locale.current.localizedString(forIdentifier: suffix) ?? suffix.uppercased()
                    label = "\(localized) (\(ext.uppercased()))"
                } else {
                    label = file.lastPathComponent
                }
                options.append(ExternalSubtitleOption(url: file, displayName: label))
            }
        }

        return options.sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    private func setEnginePlaying(_ playing: Bool) {
        frameStateLock.lock()
        engineIsPlaying = playing
        frameStateLock.unlock()
    }

    internal func getLastPresentedFrame() -> DecodedVideoFrame? {
        frameStateLock.lock()
        defer { frameStateLock.unlock() }
        return lastPresentedFrame
    }

    internal func setLastPresentedFrame(_ frame: DecodedVideoFrame?) {
        frameStateLock.lock()
        lastPresentedFrame = frame
        frameStateLock.unlock()
    }

    private func updateSleepAssertion(preventSleep: Bool) {
        sleepAssertionLock.lock()
        defer { sleepAssertionLock.unlock() }
        if preventSleep {
            guard !hasSleepAssertion else { return }
            var id: IOPMAssertionID = 0
            let reason = "Luma is playing video" as CFString
            let res = IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                reason,
                &id
            )
            if res == kIOReturnSuccess {
                sleepAssertionID = id
                hasSleepAssertion = true
            }
        } else if hasSleepAssertion {
            IOPMAssertionRelease(sleepAssertionID)
            sleepAssertionID = 0
            hasSleepAssertion = false
        }
    }

    internal func updateUI(_ block: @escaping @Sendable () -> Void) {
        let wrapped: @Sendable () -> Void = { [weak self] in
            let previousState = self?.state
            block()
            if let self, self.state != previousState {
                self.onPlaybackStateChanged?(self.state)
            }
        }
        if Thread.isMainThread {
            wrapped()
        } else {
            DispatchQueue.main.async(execute: wrapped)
        }
    }
}
