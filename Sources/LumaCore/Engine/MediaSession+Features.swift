import AppKit
import Foundation

extension MediaSession {
    // MARK: - Video Enhancements, Auto-Crop & Color Scopes

    public func requestImmediateRedraw() {
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func clearClipExportStatus() {
        updateUI {
            self.clipExportError = nil
            self.lastExportedClipURL = nil
        }
    }

    public func updateVideoEnhancements(_ updated: VideoEnhancementSettings) {
        let prevCrop = videoEnhancements.autoCropBlackBars
        updateUI {
            self.videoEnhancements = updated
            if !updated.autoCropBlackBars {
                self.autoCropRect = .full
            }
        }
        if !prevCrop && updated.autoCropBlackBars, let frame = getLastPresentedFrame() {
            let crop = blackBarTracker.updateIfNeeded(frame: frame, forceSample: true)
            updateUI { self.autoCropRect = crop }
        } else if !updated.autoCropBlackBars {
            blackBarTracker.reset()
        }
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
    }

    public func publishColorScopes(_ snapshot: ColorScopeSnapshot) {
        updateUI {
            self.colorScopes = snapshot
        }
    }

    // MARK: - Audio Mixer, 10-Band EQ, Night DRC, Downmix & Spatial Output

    public func updateAudioMixerState(_ newState: AudioMixerState) {
        let prevChannelMode = audioMixerState.channelMode
        let prevDownmix = audioMixerState.downmix
        let srcChannels = metadata?.audioTracks.first(where: { $0.id == selectedAudioTrackID })?.channels ?? 2
        let targetOutChannels = audioEngine.resolvedOutputChannelCount(
            for: newState.channelMode,
            sourceAudioChannels: srcChannels
        )

        audioEngine.applyMixerState(newState, targetGraphChannels: targetOutChannels)

        if prevChannelMode != newState.channelMode || prevDownmix != newState.downmix {
            audioDecoder.updateResamplerConfiguration(
                outputChannels: targetOutChannels,
                downmixSettings: newState.downmix
            )
        }

        if let encoded = try? JSONEncoder().encode(newState) {
            UserDefaults.standard.set(encoded, forKey: "luma.audioMixerState")
        }

        let hwCh = audioEngine.hardwareOutputChannelCount
        updateUI {
            self.audioMixerState = newState
            self.hardwareAudioChannels = hwCh
        }
    }

    public func applyAudioPreset(_ preset: AudioPreset) {
        var next = audioMixerState
        next.preset = preset
        next.bandGains = preset.defaultBandGains
        next.preampDB = preset.defaultPreampDB
        next.nightModeDRC = preset.enablesNightDRC
        next.downmix = preset.defaultDownmix
        updateAudioMixerState(next)
    }

    // MARK: - Dual Bilingual Subtitles & Word Lookup

    public func selectSecondarySubtitleTrack(id streamID: Int32) {
        guard let meta = metadata else { return }
        if streamID < 0 {
            subtitleEngine.clearSecondary()
            updateUI {
                self.selectedSecondarySubtitleTrackID = -1
                self.secondaryExternalSubtitleURL = nil
                self.secondaryGeneratedLabel = nil
                self.activeSecondarySubtitleCue = nil
                self.searchIndexRevision &+= 1
            }
            if let frame = getLastPresentedFrame() { onFrameNeedsImmediateDisplay?(frame) }
            return
        }

        let url = meta.url
        let gen = bumpOpenGenerationForAuxiliaryTask()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let cues: [SubtitleCue]
            if let cached = self.indexedSubtitleCues[streamID] {
                cues = cached
            } else {
                cues = SubtitleEngine.extractAllTextCues(from: url, streamIndex: streamID)
            }
            guard self.isCurrentOpenGeneration(gen) else { return }
            self.subtitleEngine.setSecondaryCues(cues)
            self.updateUI {
                self.indexedSubtitleCues[streamID] = cues
                self.selectedSecondarySubtitleTrackID = streamID
                self.secondaryExternalSubtitleURL = nil
                self.secondaryGeneratedLabel = nil
                self.searchIndexRevision &+= 1
            }
            if let frame = self.getLastPresentedFrame() { self.onFrameNeedsImmediateDisplay?(frame) }
        }
    }

    public func loadSecondaryExternalSubtitle(url: URL) throws {
        try subtitleEngine.loadSecondaryExternalFile(at: url)
        updateUI {
            self.selectedSecondarySubtitleTrackID = -1
            self.secondaryExternalSubtitleURL = url
            self.secondaryGeneratedLabel = url.lastPathComponent
            self.searchIndexRevision &+= 1
        }
        if let frame = getLastPresentedFrame() { onFrameNeedsImmediateDisplay?(frame) }
    }

    public func wordTokensForActiveSubtitle(targetDrawableWidth: CGFloat) -> [SubtitleWordToken] {
        guard let cue = currentSubtitleCueForRender(), !cue.text.isEmpty, cue.bitmap == nil else {
            return []
        }
        let clampedW = max(320, min(2800, Int(targetDrawableWidth)))
        let fontSize = max(18.0, min(64.0, CGFloat(clampedW) * 0.026 * CGFloat(subtitleScale)))
        return SubtitleRasterizer.wordTokens(
            cue: cue,
            maxWidth: Int(CGFloat(clampedW) * 0.85),
            fontSize: fontSize,
            fontStyle: subtitleFontStyle,
            backgroundStyle: subtitleBackgroundStyle
        )
    }

    public func currentPrimaryTextCuesSnapshot() -> [SubtitleCue] {
        var cues = subtitleEngine.currentTextCues()
        if cues.isEmpty, selectedSubtitleTrackID >= 0, let indexed = indexedSubtitleCues[selectedSubtitleTrackID] {
            cues = indexed
        }
        return cues
    }

    public func applyTranslatedSecondaryCues(
        _ translatedCues: [SubtitleCue],
        sourceCues: [SubtitleCue],
        languageCode: String,
        saveSRT: Bool
    ) -> String {
        subtitleEngine.setSecondaryCues(translatedCues)
        var savedURL: URL?
        if saveSRT, let mediaURL = metadata?.url {
            savedURL = SubtitleAIService.saveBilingualSRT(
                primary: sourceCues,
                secondary: translatedCues,
                nextTo: mediaURL,
                languageCode: languageCode
            )
        }
        let localizedName = Locale.current.localizedString(forIdentifier: languageCode) ?? languageCode
        let labelText = "Two Languages (\(localizedName))"
        let nowPTS = clock.currentMediaTime()
        let activeSec = subtitleEngine.activeSecondaryCue(at: nowPTS, delay: subtitleDelay)
        if let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }
        let finalURL = savedURL
        let mediaURL = metadata?.url
        updateUI {
            self.selectedSecondarySubtitleTrackID = -1
            self.secondaryExternalSubtitleURL = finalURL
            self.secondaryGeneratedLabel = labelText
            self.activeSecondarySubtitleCue = activeSec
            self.aiSubtitleProgress = nil
            self.searchIndexRevision &+= 1
            if let mediaURL {
                self.refreshDiscoveredExternalSubtitles(for: mediaURL)
            }
        }
        return labelText
    }

    public func applyLiveBilingualUpdate(
        primaryFinalized: [SubtitleCue],
        primaryVolatile: [SubtitleCue],
        secondaryFinalized: [SubtitleCue],
        secondaryVolatile: [SubtitleCue],
        label: String,
        generation: UInt64
    ) {
        guard isCurrentLiveGeneration(generation) else { return }
        subtitleEngine.setGeneratedCues(primaryFinalized, volatile: primaryVolatile)
        subtitleEngine.setSecondaryCues(secondaryFinalized + secondaryVolatile)

        if let maxEnd = primaryFinalized.last?.endTime ?? primaryVolatile.last?.endTime {
            updateLiveAIProgress(latestPTS: maxEnd)
        }

        let nowPTS = clock.currentMediaTime()
        let activeNow = subtitleEngine.activeCue(at: nowPTS, delay: subtitleDelay)
        let activeSec = subtitleEngine.activeSecondaryCue(at: nowPTS, delay: subtitleDelay)
        if state != .playing, let frame = getLastPresentedFrame() {
            onFrameNeedsImmediateDisplay?(frame)
        }

        updateUI {
            self.selectedSubtitleTrackID = -1
            self.externalSubtitleURL = nil
            self.generatedSubtitleLabel = label
            self.activeSubtitleCue = activeNow
            self.selectedSecondarySubtitleTrackID = -1
            self.secondaryExternalSubtitleURL = nil
            self.secondaryGeneratedLabel = label
            self.activeSecondarySubtitleCue = activeSec
        }
    }

    // MARK: - Fast Semantic Subtitle & Chapter Search

    public func ensureSearchIndexReady() {
        let subID = selectedSubtitleTrackID
        guard subID >= 0, let url = metadata?.url else { return }
        if !subtitleEngine.currentTextCues().isEmpty || indexedSubtitleCues[subID] != nil {
            return
        }
        let gen = bumpOpenGenerationForAuxiliaryTask()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let cues = SubtitleEngine.extractAllTextCues(from: url, streamIndex: subID)
            guard self.isCurrentOpenGeneration(gen) else { return }
            self.updateUI {
                self.indexedSubtitleCues[subID] = cues
                self.searchIndexRevision &+= 1
            }
        }
    }

    public func searchSubtitlesAndChapters(query: String, maxResults: Int = 80) -> [SubtitleSearchResult] {
        var primary = subtitleEngine.currentTextCues()
        if selectedSubtitleTrackID >= 0, let fullIndexed = indexedSubtitleCues[selectedSubtitleTrackID], fullIndexed.count > primary.count {
            primary = fullIndexed
        }
        let secondary = subtitleEngine.currentSecondaryTextCues()
        let chapters = metadata?.chapters ?? []
        return SubtitleSearchIndex.search(
            query: query,
            primaryCues: primary,
            secondaryCues: secondary,
            chapters: chapters,
            maxResults: maxResults
        )
    }

    // MARK: - Background Waveform Envelope & Smart Silence / Intro Skip

    internal func scheduleBackgroundWaveformScan(for url: URL, audioStreamIndex: Int32, generation: UInt64) {
        waveformTask?.cancel()
        if let cached = historyStore.loadCachedWaveform(for: url), !cached.buckets.isEmpty {
            updateUI {
                guard self.isCurrentOpenGeneration(generation) else { return }
                self.waveformEnvelope = cached
            }
            return
        }

        waveformTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            guard let envelope = try? AudioTrackExtractor.extractWaveformAndSilences(
                from: url,
                preferredStreamIndex: audioStreamIndex,
                targetBuckets: 1_000
            ) else {
                return
            }
            try? Task.checkCancellation()
            guard self.isCurrentOpenGeneration(generation) else { return }
            self.historyStore.saveCachedWaveform(envelope, for: url)
            self.updateUI {
                guard self.isCurrentOpenGeneration(generation) else { return }
                self.waveformEnvelope = envelope
            }
        }
    }

    public func setSkipSilenceEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: "luma.skipSilenceEnabled")
        updateUI { self.skipSilenceEnabled = enabled }
        if !enabled && isTemporarilyRampingSilence {
            isTemporarilyRampingSilence = false
            applyEffectivePlaybackRate(baseUserRate)
        }
    }

    public func skipActiveIntro() {
        guard let target = skipIntroTarget else { return }
        seek(to: target)
        updateUI {
            self.skipIntroTarget = nil
            self.skipIntroLabel = nil
        }
    }

    internal func evaluateSmartSilenceAndIntro(at nowPTS: TimeInterval) {
        if skipSilenceEnabled && state == .playing && watchParty.role == .idle {
            let inSilence = waveformEnvelope.silenceIntervals.contains { nowPTS >= $0.start && nowPTS <= $0.end }
            if inSilence && !isTemporarilyRampingSilence {
                isTemporarilyRampingSilence = true
                applyEffectivePlaybackRate(max(baseUserRate, 2.0))
            } else if !inSilence && isTemporarilyRampingSilence {
                isTemporarilyRampingSilence = false
                applyEffectivePlaybackRate(baseUserRate)
            }
        } else if isTemporarilyRampingSilence {
            isTemporarilyRampingSilence = false
            applyEffectivePlaybackRate(baseUserRate)
        }

        let intro = AudioTrackExtractor.detectIntroSkipWindow(
            chapters: metadata?.chapters ?? [],
            silenceIntervals: waveformEnvelope.silenceIntervals,
            currentTime: nowPTS,
            duration: duration
        )
        if skipIntroTarget != intro?.targetTime || skipIntroLabel != intro?.label {
            skipIntroTarget = intro?.targetTime
            skipIntroLabel = intro?.label
        }
    }

    // MARK: - A-B Loop Export

    public func setABLoopRange(start: TimeInterval, end: TimeInterval) {
        let s = max(0, min(start, end))
        let e = max(s + 0.25, end)
        frameStateLock.lock()
        engineLoopStart = s
        engineLoopEnd = e
        frameStateLock.unlock()
        updateUI {
            self.loopStart = s
            self.loopEnd = e
        }
    }

    public func startABClipExport(
        preset: ClipExportPreset,
        maxHeight: Int = 720,
        gifFPS: Int = 15,
        burnInSubtitles: Bool = true,
        outputURL: URL? = nil
    ) {
        guard let meta = metadata else { return }
        let startT = loopStart ?? max(0, currentTime - 5.0)
        let endT = loopEnd ?? min(max(startT + 5.0, duration > 0 ? duration : startT + 10.0), startT + 15.0)
        let resolvedOut = outputURL ?? ClipExporter.defaultExportURL(
            for: meta.url,
            preset: preset,
            startTime: startT,
            endTime: endT
        )

        var primaryCues = subtitleEngine.currentTextCues()
        if selectedSubtitleTrackID >= 0, let indexed = indexedSubtitleCues[selectedSubtitleTrackID], indexed.count > primaryCues.count {
            primaryCues = indexed
        }
        let secondaryCues = subtitleEngine.currentSecondaryTextCues()
        let req = ClipExportRequest(
            sourceURL: meta.url,
            outputURL: resolvedOut,
            startTime: startT,
            endTime: endT,
            preset: preset,
            maxHeight: maxHeight,
            gifFPS: gifFPS,
            burnInSubtitles: burnInSubtitles,
            audioStreamIndex: selectedAudioTrackID,
            subtitleCues: primaryCues,
            secondarySubtitleCues: secondaryCues,
            subtitleDelay: subtitleDelay,
            subtitleFontStyle: subtitleFontStyle,
            subtitleBackgroundStyle: subtitleBackgroundStyle,
            cropRect: videoEnhancements.autoCropBlackBars ? autoCropRect : .full
        )

        exportTask?.cancel()
        updateUI {
            self.clipExportError = nil
            self.lastExportedClipURL = nil
            self.clipExportProgress = 0.0
        }

        exportTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let strongSelf = self else { return }
            do {
                let finalURL = try await ClipExporter.export(request: req) { pct in
                    strongSelf.updateUI { strongSelf.clipExportProgress = pct }
                }
                strongSelf.updateUI {
                    strongSelf.clipExportProgress = nil
                    strongSelf.lastExportedClipURL = finalURL
                }
            } catch ClipExportError.cancelled {
                strongSelf.updateUI {
                    strongSelf.clipExportProgress = nil
                }
            } catch {
                strongSelf.updateUI {
                    strongSelf.clipExportProgress = nil
                    strongSelf.clipExportError = error.localizedDescription
                }
            }
        }
    }

    public func cancelABClipExport() {
        exportTask?.cancel()
        exportTask = nil
        updateUI {
            self.clipExportProgress = nil
        }
    }

    // MARK: - Watch Together Hooks

    internal func configureWatchPartyHooks() {
        watchParty.localMediaFingerprintProvider = { [weak self] in
            guard let url = self?.metadata?.url else { return nil }
            return MediaFingerprint.compute(for: url)
        }
        watchParty.localPlaybackStateProvider = { [weak self] in
            guard let self else { return (0, false, 1.0) }
            return (self.clock.currentMediaTime(), self.state == .playing, self.baseUserRate)
        }
        watchParty.onApplyRemoteSeek = { [weak self] targetPTS, shouldPlay, rate in
            DispatchQueue.main.async {
                guard let self else { return }
                self.baseUserRate = rate
                self.applyEffectivePlaybackRate(rate)
                self.seek(to: targetPTS)
                if shouldPlay {
                    self.play()
                } else {
                    self.pause()
                }
            }
        }
        watchParty.onApplyRemotePlayPause = { [weak self] shouldPlay, pts, rate in
            DispatchQueue.main.async {
                guard let self else { return }
                self.baseUserRate = rate
                self.applyEffectivePlaybackRate(rate)
                if abs(self.clock.currentMediaTime() - pts) > 0.5 {
                    self.seek(to: pts)
                }
                if shouldPlay {
                    self.play()
                } else {
                    self.pause()
                }
            }
        }
        watchParty.onApplyDriftRate = { [weak self] nudgeRate in
            DispatchQueue.main.async {
                self?.applyEffectivePlaybackRate(nudgeRate)
            }
        }
    }
}
