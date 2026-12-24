import AppKit
import LumaCore
import SwiftUI
@preconcurrency import Translation

struct FloatingHUDView: View {
    @Bindable var session: MediaSession
    @Bindable var playlist: PlaylistManager
    @Bindable var hudModel: HUDVisibilityModel
    let onOpenFile: () -> Void
    let onOpenRecentFile: (URL, Bool) -> Void
    let onAddToPlaylist: () -> Void
    let onSelectPlaylistItem: (PlaylistItem) -> Void
    let onOpenExternalSubtitle: () -> Void
    var onOpenSecondaryExternalSubtitle: (() -> Void)? = nil
    let onToggleFullscreen: () -> Void
    let onTogglePiP: () -> Void
    let onCaptureScreenshot: () -> Void
    let onUserInteraction: () -> Void
    var onSelectAspectRatio: ((VideoAspectRatioMode) -> Void)? = nil
    var onShowShortcuts: (() -> Void)? = nil
    var onHUDFrameChanged: ((CGRect) -> Void)? = nil

    @State private var showRemainingTime = false
    @State private var hudOffset: CGSize = .zero
    @State private var activeDragTranslation: CGSize = .zero
    @State private var hudSize: CGSize = CGSize(width: 740, height: 94)
    @State private var aiSheetTranslateOnly = false
    @State private var translationState = LiveAITranslationState()
    @State private var recentThumbnails: [String: NSImage] = [:]

    private let speedPresets: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    var body: some View {
        GeometryReader { canvasGeo in
            let canvasSize = canvasGeo.size
            let centerPoint = clampedHUDCenter(
                offset: CGSize(
                    width: hudOffset.width + activeDragTranslation.width,
                    height: hudOffset.height + activeDragTranslation.height
                ),
                canvasSize: canvasSize
            )
            let previewBelow = centerPoint.y < canvasSize.height * 0.38
            let isTopTitleVisible = (session.metadata != nil && hudModel.isHUDVisible && !hudModel.isPiPActive)
            let baseOverlayTopOffset: CGFloat = isTopTitleVisible ? 44 : 18

            ZStack {
                if session.metadata == nil {
                    BrushedMetalBackdrop()
                        .transition(.opacity)
                }

                if session.state == .idle {
                    IdleLandingView(
                        recentFiles: session.recentFiles,
                        availableHeight: canvasSize.height,
                        thumbnails: $recentThumbnails,
                        onOpenFile: onOpenFile,
                        onOpenRecent: onOpenRecentFile,
                        onRemoveRecent: { fileKey in
                            for key in recentThumbnails.keys where key.hasPrefix("\(fileKey)#") {
                                recentThumbnails.removeValue(forKey: key)
                            }
                            session.removeRecentFile(fileKey: fileKey)
                        },
                        onClearRecents: {
                            recentThumbnails.removeAll()
                            session.clearRecentFiles()
                        },
                        onShowShortcuts: { onShowShortcuts?() }
                    )
                } else if case .failed(let message) = session.state {
                    errorOverlayView(message: message)
                } else if session.state == .loading {
                    ProgressView("Opening media…")
                        .padding(.horizontal, 24)
                        .padding(.vertical, 18)
                        .foregroundStyle(.white)
                        .brushedMetalSurface(.panel, cornerRadius: 16, translucent: true)
                }

                if let meta = session.metadata, hudModel.isHUDVisible, !hudModel.isPiPActive {
                    VStack {
                        HStack(spacing: 6) {
                            Image(systemName: meta.videoTracks.isEmpty ? "music.note" : "film")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.white.opacity(0.68))

                            Text(meta.displayName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white.opacity(0.92))
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 5)
                        .brushedMetalCapsule(.pill, translucent: true)
                        .frame(maxWidth: 520)
                        .padding(.horizontal, 88)
                        .padding(.top, hudModel.isFullscreen ? 12 : 9)
                        Spacer()
                    }
                    .transition(.opacity)
                    .allowsHitTesting(false)
                }

                if (hudModel.showStatsOverlay || hudModel.showColorScopes) && session.metadata != nil && !hudModel.isPiPActive {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 8) {
                                if hudModel.showStatsOverlay {
                                    StatsOverlayView(session: session)
                                }
                                if hudModel.showColorScopes {
                                    ColorScopesCardView(session: session)
                                }
                            }
                            Spacer()
                        }
                        Spacer()
                    }
                    .padding(.top, 52)
                    .padding(.leading, 20)
                    .transition(.opacity)
                }

                if hudModel.showSubtitleSearch && session.metadata != nil && !hudModel.isPiPActive {
                    VStack {
                        SubtitleSearchDrawer(
                            session: session,
                            onStartAITranscribe: {
                                aiSheetTranslateOnly = false
                                hudModel.showAISubtitleSheet = true
                            },
                            onClose: {
                                hudModel.showSubtitleSearch = false
                            }
                        )
                        .padding(.top, baseOverlayTopOffset)
                        Spacer()
                    }
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                if let skipLabel = session.skipIntroLabel,
                   session.skipIntroTarget != nil,
                   session.metadata != nil,
                   !hudModel.isPiPActive {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Button {
                                onUserInteraction()
                                session.skipActiveIntro()
                            } label: {
                                Label("\(skipLabel) [K]", systemImage: "forward.end.fill")
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(MetalActionButtonStyle(prominent: true))
                            .padding(.trailing, 24)
                            .padding(.bottom, 134)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .trailing)))
                }

                if let toast = hudModel.toastMessage, !hudModel.isPiPActive {
                    VStack {
                        if hudModel.showSubtitleSearch {
                            Spacer()
                        }
                        Text(toast)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .padding(.horizontal, 15)
                            .padding(.vertical, 7)
                            .brushedMetalCapsule(.pill, translucent: true)
                            .padding(.top, hudModel.showSubtitleSearch ? 0 : baseOverlayTopOffset)
                            .padding(.bottom, hudModel.showSubtitleSearch ? 136 : 0)
                        if !hudModel.showSubtitleSearch {
                            Spacer()
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: hudModel.showSubtitleSearch ? .bottom : .top)))
                    .allowsHitTesting(false)
                }

                if let aiProgress = session.aiSubtitleProgress, !hudModel.isPiPActive {
                    let offsetBottom = hudModel.showSubtitleSearch
                    let stackedOffset = hudModel.toastMessage != nil ? (baseOverlayTopOffset + 40) : baseOverlayTopOffset
                    let bottomPad: CGFloat = hudModel.toastMessage != nil ? 176 : 136
                    VStack {
                        if offsetBottom {
                            Spacer()
                        }
                        HStack(spacing: 10) {
                            if let pct = aiProgress.fraction {
                                ProgressView(value: pct, total: 1.0)
                                    .progressViewStyle(.circular)
                                    .controlSize(.small)
                            } else {
                                ProgressView()
                                    .controlSize(.small)
                            }
                            Text(aiProgress.stage)
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.white)
                            if let pct = aiProgress.fraction {
                                Text("\(Int((pct * 100).rounded()))%")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                            Button {
                                session.cancelAISubtitles()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.white.opacity(0.7))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 15)
                        .padding(.vertical, 8)
                        .brushedMetalCapsule(.pill, translucent: true)
                        .padding(.top, offsetBottom ? 0 : stackedOffset)
                        .padding(.bottom, offsetBottom ? bottomPad : 0)
                        if !offsetBottom {
                            Spacer()
                        }
                    }
                    .transition(.opacity)
                }

                if hudModel.showAISubtitleSheet && session.metadata != nil && !hudModel.isPiPActive {
                    AISubtitleGeneratorCard(
                        session: session,
                        translateOnlyDefault: aiSheetTranslateOnly,
                        onStart: { spokenLocale, targetLang, translateOnly, bilingualMode, saveSRT in
                            hudModel.showAISubtitleSheet = false
                            startAISubtitleFlow(
                                spokenLocale: spokenLocale,
                                targetLanguage: targetLang,
                                translateOnly: translateOnly,
                                bilingualMode: bilingualMode,
                                saveSRT: saveSRT
                            )
                        },
                        onCancel: {
                            hudModel.showAISubtitleSheet = false
                        }
                    )
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                }

                if hudModel.showExportSheet && session.metadata != nil && !hudModel.isPiPActive {
                    ExportSelectionSheet(
                        session: session,
                        onClose: {
                            hudModel.showExportSheet = false
                        }
                    )
                    .transition(.scale(scale: 0.96).combined(with: .opacity))
                }

                if hudModel.isPlaylistVisible && session.metadata != nil && !hudModel.isPiPActive {
                    HStack {
                        Spacer()
                        PlaylistDrawerView(
                            playlist: playlist,
                            onSelect: onSelectPlaylistItem,
                            onAddFiles: onAddToPlaylist,
                            onClose: { hudModel.isPlaylistVisible = false }
                        )
                        .padding(.top, 44)
                        .padding(.trailing, 16)
                        .padding(.bottom, 128)
                    }
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                if session.metadata != nil && hudModel.isHUDVisible {
                    if hudModel.isPiPActive {
                        PiPMiniHUDView(
                            session: session,
                            onTogglePiP: onTogglePiP,
                            onUserInteraction: onUserInteraction
                        )
                        .transition(.opacity)
                    } else {
                        BottomControlHUDView(
                            session: session,
                            hudModel: hudModel,
                            showRemainingTime: $showRemainingTime,
                            preferPreviewBelow: previewBelow,
                            speedPresets: speedPresets,
                            onOpenExternalSubtitle: onOpenExternalSubtitle,
                            onOpenSecondaryExternalSubtitle: { onOpenSecondaryExternalSubtitle?() },
                            onToggleFullscreen: onToggleFullscreen,
                            onTogglePiP: onTogglePiP,
                            onCaptureScreenshot: onCaptureScreenshot,
                            onUserInteraction: onUserInteraction,
                            onSelectAspectRatio: onSelectAspectRatio,
                            onStartAISubtitles: {
                                aiSheetTranslateOnly = false
                                hudModel.showAISubtitleSheet = true
                            },
                            onStartAITranslate: {
                                aiSheetTranslateOnly = true
                                hudModel.showAISubtitleSheet = true
                            }
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .gesture(hudDragGesture(canvasSize: canvasSize))
                        .background(
                            GeometryReader { hudGeo in
                                let globalFrame = hudGeo.frame(in: .global)
                                Color.clear
                                    .onAppear {
                                        hudSize = hudGeo.size
                                        onHUDFrameChanged?(globalFrame)
                                    }
                                    .onChange(of: globalFrame) { _, newFrame in
                                        hudSize = newFrame.size
                                        onHUDFrameChanged?(newFrame)
                                    }
                            }
                        )
                        .position(x: centerPoint.x, y: centerPoint.y)
                        .transition(.opacity)
                    }
                } else {
                    Color.clear
                        .frame(width: 0, height: 0)
                        .onAppear { onHUDFrameChanged?(.zero) }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .coordinateSpace(name: "hudCanvas")
        }
        .animation(.easeInOut(duration: 0.2), value: hudModel.isHUDVisible)
        .animation(.easeInOut(duration: 0.15), value: hudModel.showStatsOverlay)
        .animation(.easeInOut(duration: 0.15), value: hudModel.showColorScopes)
        .animation(.easeInOut(duration: 0.18), value: hudModel.showSubtitleSearch)
        .animation(.easeInOut(duration: 0.15), value: hudModel.showExportSheet)
        .animation(.easeInOut(duration: 0.2), value: hudModel.isPlaylistVisible)
        .animation(.easeInOut(duration: 0.15), value: hudModel.toastMessage)
        .animation(.easeInOut(duration: 0.15), value: hudModel.showAISubtitleSheet)
        .onChange(of: hudModel.isPiPActive) { _, isPiP in
            if isPiP {
                onHUDFrameChanged?(.zero)
            }
        }
        .onChange(of: session.state) { _, newState in
            if newState != .playing && session.metadata != nil {
                onUserInteraction()
            }
        }
        .modifier(TranslationRunnerModifier(
            translationState: translationState,
            session: session,
            hudModel: hudModel
        ))
        .onAppear {
            let stateRef = translationState
            session.onLiveAISeekRestartRequested = { locale, targetLang, bilingual, saveSRT, newStart in
                let sourceLang = Locale(identifier: locale).language.languageCode?.identifier ?? "en"
                Task { @MainActor [weak stateRef] in
                    guard let stateRef, let targetLang else { return }
                    stateRef.trigger(
                        spokenLocale: locale,
                        sourceLang: sourceLang,
                        targetLanguage: targetLang,
                        translateOnly: false,
                        bilingualMode: bilingual,
                        saveSRT: saveSRT,
                        startSeconds: newStart
                    )
                }
            }
            session.onLiveAICancelled = { [weak stateRef] in
                Task { @MainActor in
                    stateRef?.activeRequest = nil
                    stateRef?.configStorage = nil
                }
            }
        }
        .onDisappear {
            session.onLiveAISeekRestartRequested = nil
            session.onLiveAICancelled = nil
        }
    }

    private func triggerTranslationRequest(
        spokenLocale: String,
        sourceLang: String,
        targetLanguage: String,
        translateOnly: Bool,
        bilingualMode: Bool,
        saveSRT: Bool,
        startSeconds: TimeInterval
    ) {
        translationState.trigger(
            spokenLocale: spokenLocale,
            sourceLang: sourceLang,
            targetLanguage: targetLanguage,
            translateOnly: translateOnly,
            bilingualMode: bilingualMode,
            saveSRT: saveSRT,
            startSeconds: startSeconds
        )
    }

    private func startAISubtitleFlow(
        spokenLocale: String,
        targetLanguage: String?,
        translateOnly: Bool,
        bilingualMode: Bool,
        saveSRT: Bool
    ) {
        let sourceLang = Locale(identifier: spokenLocale).language.languageCode?.identifier ?? "en"
        if let target = targetLanguage,
           !target.isEmpty,
           Locale.Language(identifier: sourceLang).minimalIdentifier != Locale.Language(identifier: target).minimalIdentifier,
           #available(macOS 15.0, *) {
            triggerTranslationRequest(
                spokenLocale: spokenLocale,
                sourceLang: sourceLang,
                targetLanguage: target,
                translateOnly: translateOnly,
                bilingualMode: bilingualMode,
                saveSRT: saveSRT,
                startSeconds: max(0.0, session.currentLiveMediaTime() - 0.5)
            )
            return
        }

        if translateOnly, let target = targetLanguage {
            let hud = hudModel
            session.translateActiveSubtitles(
                to: target,
                sourceLanguageID: sourceLang,
                saveSRT: saveSRT,
                bilingualMode: bilingualMode
            ) { result in
                if case .failure(let err) = result {
                    Task { @MainActor in hud.showToast(err.localizedDescription) }
                }
            }
        } else {
            let hud = hudModel
            session.startLiveAISubtitles(speechLocaleID: spokenLocale, saveSRT: saveSRT) { result in
                if case .failure(let err) = result {
                    Task { @MainActor in hud.showToast(err.localizedDescription) }
                }
            }
        }
    }

    private func defaultHUDCenter(in canvasSize: CGSize) -> CGPoint {
        let halfW = min(hudSize.width, max(100, canvasSize.width - 32)) * 0.5
        let halfH = hudSize.height * 0.5
        return CGPoint(
            x: max(halfW + 16, canvasSize.width * 0.5),
            y: max(halfH + 16, canvasSize.height - 22 - halfH)
        )
    }

    private func clampedHUDCenter(offset: CGSize, canvasSize: CGSize) -> CGPoint {
        let base = defaultHUDCenter(in: canvasSize)
        let halfW = min(hudSize.width, max(100, canvasSize.width - 32)) * 0.5
        let halfH = hudSize.height * 0.5
        let minX = halfW + 16
        let maxX = max(minX, canvasSize.width - halfW - 16)
        let minY = halfH + 16
        let maxY = max(minY, canvasSize.height - halfH - 16)

        return CGPoint(
            x: min(maxX, max(minX, base.x + offset.width)),
            y: min(maxY, max(minY, base.y + offset.height))
        )
    }

    private func hudDragGesture(canvasSize: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .named("hudCanvas"))
            .onChanged { value in
                onUserInteraction()
                activeDragTranslation = value.translation
            }
            .onEnded { value in
                onUserInteraction()
                let base = defaultHUDCenter(in: canvasSize)
                let finalCenter = clampedHUDCenter(
                    offset: CGSize(
                        width: hudOffset.width + value.translation.width,
                        height: hudOffset.height + value.translation.height
                    ),
                    canvasSize: canvasSize
                )
                hudOffset = CGSize(width: finalCenter.x - base.x, height: finalCenter.y - base.y)
                activeDragTranslation = .zero
            }
    }

    private func errorOverlayView(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 32))
                .foregroundStyle(.yellow)
            Text("Unable to Play File")
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            Button("Open Another File…", action: onOpenFile)
                .buttonStyle(MetalActionButtonStyle(prominent: true))
        }
        .padding(28)
        .brushedMetalSurface(.panel, cornerRadius: 20, translucent: false)
    }
}

private struct PiPMiniHUDView: View {
    @Bindable var session: MediaSession
    let onTogglePiP: () -> Void
    let onUserInteraction: () -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack(spacing: 8) {
                Button {
                    onUserInteraction()
                    session.togglePlayPause()
                } label: {
                    Image(systemName: session.state == .playing ? "pause.fill" : "play.fill")
                        .font(.system(size: 14, weight: .semibold))
                }
                .buttonStyle(MetalTransportButtonStyle(diameter: 32))

                Button(action: onTogglePiP) {
                    Image(systemName: "pip.exit")
                        .font(.system(size: 13))
                }
                .buttonStyle(MetalIconButtonStyle(size: 28))
                .help("Exit Picture in Picture (⌥⌘P)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .brushedMetalCapsule(.panel, translucent: true)
            .padding(.bottom, 14)
        }
    }
}

private struct BottomControlHUDView: View {
    let session: MediaSession
    @Bindable var hudModel: HUDVisibilityModel
    @Binding var showRemainingTime: Bool
    let preferPreviewBelow: Bool
    let speedPresets: [Double]
    let onOpenExternalSubtitle: () -> Void
    let onOpenSecondaryExternalSubtitle: () -> Void
    let onToggleFullscreen: () -> Void
    let onTogglePiP: () -> Void
    let onCaptureScreenshot: () -> Void
    let onUserInteraction: () -> Void
    let onSelectAspectRatio: ((VideoAspectRatioMode) -> Void)?
    let onStartAISubtitles: () -> Void
    let onStartAITranslate: () -> Void

    @State private var showVideoEnhancements = false
    @State private var showAudioMixer = false

    var body: some View {
        VStack(spacing: 10) {
            ScrubTimelineRow(
                session: session,
                showRemainingTime: $showRemainingTime,
                preferPreviewBelow: preferPreviewBelow,
                showWaveform: hudModel.showWaveform,
                onScrubbingChanged: { hudModel.isScrubbingTimeline = $0 },
                onUserInteraction: onUserInteraction
            )

            HStack(spacing: 12) {
                TransportControlsRow(session: session, onUserInteraction: onUserInteraction)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 3)
                    .brushedMetalCapsule(.recessed, translucent: false, showsShadow: false)

                VolumeControlsView(session: session, onUserInteraction: onUserInteraction)

                Spacer()

                HStack(spacing: 4) {
                    SpeedMenuView(
                        session: session,
                        speedPresets: speedPresets,
                        onUserInteraction: onUserInteraction
                    )
                    ScalingMenuView(
                        session: session,
                        onUserInteraction: onUserInteraction,
                        onSelectAspectRatio: onSelectAspectRatio
                    )
                    TracksMenuView(
                        session: session,
                        hudModel: hudModel,
                        onOpenExternalSubtitle: onOpenExternalSubtitle,
                        onOpenSecondaryExternalSubtitle: onOpenSecondaryExternalSubtitle,
                        onUserInteraction: onUserInteraction,
                        onStartAISubtitles: onStartAISubtitles,
                        onStartAITranslate: onStartAITranslate
                    )

                    Button {
                        onUserInteraction()
                        showVideoEnhancements.toggle()
                    } label: {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 12.5))
                    }
                    .buttonStyle(MetalIconButtonStyle(
                        size: 29,
                        isActive: showVideoEnhancements || session.videoEnhancements != .default || session.scalingMode == .metalFX
                    ))
                    .help("Video Shaders, MetalFX & Auto-Crop")
                    .popover(isPresented: $showVideoEnhancements, arrowEdge: .top) {
                        VideoEnhancementPopover(session: session, hudModel: hudModel, onUserInteraction: onUserInteraction)
                    }

                    Button {
                        onUserInteraction()
                        showAudioMixer.toggle()
                    } label: {
                        Image(systemName: "slider.vertical.3")
                            .font(.system(size: 12.5))
                    }
                    .buttonStyle(MetalIconButtonStyle(
                        size: 29,
                        isActive: showAudioMixer || session.audioMixerState.preset != .bypass || session.audioMixerState.nightModeDRC || session.skipSilenceEnabled
                    ))
                    .help("Audio Mixer, EQ & Night Mode")
                    .popover(isPresented: $showAudioMixer, arrowEdge: .top) {
                        AudioMixerPopover(session: session, hudModel: hudModel, onUserInteraction: onUserInteraction)
                    }

                    Button {
                        onUserInteraction()
                        session.ensureSearchIndexReady()
                        hudModel.showSubtitleSearch.toggle()
                    } label: {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 12.5))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29, isActive: hudModel.showSubtitleSearch))
                    .help("Search Subtitles & Chapters (⌘F)")

                    Button {
                        onUserInteraction()
                        hudModel.showExportSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 12.5))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29, isActive: hudModel.showExportSheet))
                    .help("Export A-B Clip / GIF (⇧⌘E)")

                    Button {
                        onUserInteraction()
                        hudModel.showWatchPartyPopover.toggle()
                    } label: {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 12))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29, isActive: hudModel.showWatchPartyPopover || session.watchParty.role != .idle))
                    .help("LAN Watch Together (⌘⇧W)")
                    .popover(isPresented: $hudModel.showWatchPartyPopover, arrowEdge: .top) {
                        WatchPartyPopover(session: session, hudModel: hudModel, onUserInteraction: onUserInteraction)
                    }

                    Button {
                        onUserInteraction()
                        hudModel.isPlaylistVisible.toggle()
                    } label: {
                        Image(systemName: "list.bullet")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29, isActive: hudModel.isPlaylistVisible))
                    .help("Playlist (P)")

                    Button {
                        onUserInteraction()
                        onCaptureScreenshot()
                    } label: {
                        Image(systemName: "camera")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29))
                    .help("Screenshot (⌘S)")

                    Button(action: onTogglePiP) {
                        Image(systemName: "pip.enter")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29, isActive: hudModel.isPiPActive))
                    .help("Picture in Picture (⌥⌘P)")

                    Button {
                        onUserInteraction()
                        hudModel.showStatsOverlay.toggle()
                    } label: {
                        Image(systemName: hudModel.showStatsOverlay ? "gauge.with.dots.needle.67percent" : "info.circle")
                            .font(.system(size: 13))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29, isActive: hudModel.showStatsOverlay))
                    .help("Pipeline Stats (I) / Color Scopes (⌥I)")

                    Button {
                        onUserInteraction()
                        onToggleFullscreen()
                    } label: {
                        Image(systemName: hudModel.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12.5))
                    }
                    .buttonStyle(MetalIconButtonStyle(size: 29))
                    .help("Fullscreen (F)")
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 11)
        .padding(.bottom, 12)
        .frame(maxWidth: 860)
        .brushedMetalSurface(.panel, cornerRadius: 20, translucent: true)
    }
}

private struct TransportControlsRow: View {
    @Bindable var session: MediaSession
    let onUserInteraction: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            if !(session.metadata?.chapters.isEmpty ?? true) {
                Button {
                    onUserInteraction()
                    session.previousChapter()
                } label: {
                    Image(systemName: "backward.end.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(MetalIconButtonStyle(size: 28))
                .help("Previous Chapter (⌥←)")
            }

            Button {
                onUserInteraction()
                session.seekRelative(-10)
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.system(size: 14))
            }
            .buttonStyle(MetalIconButtonStyle(size: 30))

            Button {
                onUserInteraction()
                session.togglePlayPause()
            } label: {
                Image(systemName: session.state == .playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .semibold))
            }
            .buttonStyle(MetalTransportButtonStyle(diameter: 38))
            .padding(.horizontal, 2)

            Button {
                onUserInteraction()
                session.seekRelative(10)
            } label: {
                Image(systemName: "goforward.10")
                    .font(.system(size: 14))
            }
            .buttonStyle(MetalIconButtonStyle(size: 30))

            if !(session.metadata?.chapters.isEmpty ?? true) {
                Button {
                    onUserInteraction()
                    session.nextChapter()
                } label: {
                    Image(systemName: "forward.end.fill")
                        .font(.system(size: 12))
                }
                .buttonStyle(MetalIconButtonStyle(size: 28))
                .help("Next Chapter (⌥→)")
            }
        }
    }
}

private struct VolumeControlsView: View {
    @Bindable var session: MediaSession
    let onUserInteraction: () -> Void

    var body: some View {
        HStack(spacing: 6) {
            Button {
                onUserInteraction()
                session.toggleMute()
            } label: {
                Image(systemName: volumeIconName)
                    .font(.system(size: 12.5))
            }
            .buttonStyle(MetalIconButtonStyle(size: 28))

            MachinedVolumeSlider(
                value: Binding(
                    get: { Double(session.isMuted ? 0 : session.volume) },
                    set: { val in
                        onUserInteraction()
                        if session.isMuted && val > 0 {
                            session.toggleMute()
                        }
                        session.setVolume(Float(val))
                    }
                )
            )
            .frame(width: 74)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .brushedMetalCapsule(.recessed, translucent: false, showsShadow: false)
    }

    private var volumeIconName: String {
        if session.isMuted || session.volume <= 0.001 {
            return "speaker.slash.fill"
        } else if session.volume < 0.45 {
            return "speaker.wave.1.fill"
        } else {
            return "speaker.wave.2.fill"
        }
    }
}

private struct SpeedMenuView: View {
    @Bindable var session: MediaSession
    let speedPresets: [Double]
    let onUserInteraction: () -> Void

    var body: some View {
        Menu {
            ForEach(speedPresets, id: \.self) { rate in
                Button {
                    onUserInteraction()
                    session.setRate(rate)
                } label: {
                    if abs(session.playbackRate - rate) < 0.01 {
                        Label(formatRateLabel(rate), systemImage: "checkmark")
                    } else {
                        Text(formatRateLabel(rate))
                    }
                }
            }
        } label: {
            Text(formatRateLabel(session.playbackRate))
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .brushedMetalCapsule(.pill, translucent: false, includeGrain: false, showsShadow: false)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Playback Speed ([ / ])")
    }
}

private struct ScalingMenuView: View {
    @Bindable var session: MediaSession
    let onUserInteraction: () -> Void
    let onSelectAspectRatio: ((VideoAspectRatioMode) -> Void)?

    var body: some View {
        Menu {
            Menu("Aspect Ratio (\(session.aspectRatioMode.shortName))") {
                ForEach(VideoAspectRatioMode.allCases) { mode in
                    Button {
                        onUserInteraction()
                        if let onSelectAspectRatio {
                            onSelectAspectRatio(mode)
                        } else {
                            session.setAspectRatioMode(mode)
                        }
                    } label: {
                        if session.aspectRatioMode == mode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Text(mode.displayName)
                        }
                    }
                }
            }

            Section("Metal Upscaling") {
                ForEach(VideoScalingMode.allCases) { mode in
                    Button {
                        onUserInteraction()
                        session.setScalingMode(mode)
                    } label: {
                        if session.scalingMode == mode {
                            Label(mode.displayName, systemImage: "checkmark")
                        } else {
                            Text(mode.displayName)
                        }
                    }
                }
            }

            Section("A-B Loop") {
                Button(session.loopStart == nil ? "Mark Loop A (L)" : (session.loopEnd == nil ? "Mark Loop B (L)" : "Clear Loop (L)")) {
                    session.toggleABLoop()
                }
                if session.loopStart != nil {
                    Button("Clear A-B Loop") {
                        session.clearABLoop()
                    }
                }
            }

            Section("Frame Step") {
                Button("Step Forward (.)") { session.stepForwardFrame() }
                Button("Step Backward (,)") { session.stepBackwardFrame() }
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Aspect Ratio (R), Scaling & Loop Settings")
    }
}

private struct TracksMenuView: View {
    @Bindable var session: MediaSession
    @Bindable var hudModel: HUDVisibilityModel
    let onOpenExternalSubtitle: () -> Void
    let onOpenSecondaryExternalSubtitle: () -> Void
    let onUserInteraction: () -> Void
    let onStartAISubtitles: () -> Void
    let onStartAITranslate: () -> Void

    var body: some View {
        Menu {
            if let audioTracks = session.metadata?.audioTracks, !audioTracks.isEmpty {
                Section("Audio") {
                    ForEach(audioTracks) { track in
                        Button {
                            onUserInteraction()
                            session.selectAudioTrack(id: track.id)
                        } label: {
                            if track.id == session.selectedAudioTrackID {
                                Label(track.displayName, systemImage: "checkmark")
                            } else {
                                Text(track.displayName)
                            }
                        }
                    }

                    Menu("Audio Delay (\(String(format: "%+.0fms", session.audioDelay * 1000)))") {
                        Button("-50ms (B)") { session.adjustAudioDelay(-0.05) }
                        Button("+50ms (N)") { session.adjustAudioDelay(0.05) }
                        Button("Reset (0ms)") { session.resetAudioDelay() }
                    }
                }
            }

            Section("Subtitles") {
                Button {
                    onUserInteraction()
                    session.selectSubtitleTrack(id: -1)
                } label: {
                    if session.selectedSubtitleTrackID < 0 && session.externalSubtitleURL == nil {
                        Label("Off", systemImage: "checkmark")
                    } else {
                        Text("Off")
                    }
                }

                if let subTracks = session.metadata?.subtitleTracks {
                    ForEach(subTracks) { track in
                        Button {
                            onUserInteraction()
                            session.selectSubtitleTrack(id: track.id)
                        } label: {
                            if track.id == session.selectedSubtitleTrackID {
                                Label(track.displayName, systemImage: "checkmark")
                            } else {
                                Text(track.displayName)
                            }
                        }
                    }
                }

                if !session.externalSubtitleTracks.isEmpty {
                    Section("Local Subtitle Files") {
                        ForEach(session.externalSubtitleTracks) { extTrack in
                            Button {
                                onUserInteraction()
                                try? session.loadExternalSubtitle(url: extTrack.url)
                            } label: {
                                if session.externalSubtitleURL?.standardizedFileURL == extTrack.url.standardizedFileURL {
                                    Label(extTrack.displayName, systemImage: "checkmark")
                                } else {
                                    Text(extTrack.displayName)
                                }
                            }
                        }
                    }
                }

                if let aiLabel = session.generatedSubtitleLabel {
                    Label(aiLabel, systemImage: "sparkles")
                }

                Divider()
                Button {
                    onUserInteraction()
                    onStartAISubtitles()
                } label: {
                    Label("Generate AI Subtitles (On-Device)…", systemImage: "sparkles")
                }

                if session.hasTranslatableTextSubtitles {
                    Button {
                        onUserInteraction()
                        onStartAITranslate()
                    } label: {
                        Label("Translate Current Subtitles…", systemImage: "translate")
                    }
                }

                Button("Load Subtitle File…", action: onOpenExternalSubtitle)

                Menu("Secondary Subtitle (Bilingual)") {
                    Button {
                        onUserInteraction()
                        session.selectSecondarySubtitleTrack(id: -1)
                    } label: {
                        if session.selectedSecondarySubtitleTrackID < 0 &&
                           session.secondaryExternalSubtitleURL == nil &&
                           session.secondaryGeneratedLabel == nil {
                            Label("Off", systemImage: "checkmark")
                        } else {
                            Text("Off")
                        }
                    }

                    if let subTracks = session.metadata?.subtitleTracks, !subTracks.isEmpty {
                        Section("Embedded") {
                            ForEach(subTracks) { track in
                                Button {
                                    onUserInteraction()
                                    session.selectSecondarySubtitleTrack(id: track.id)
                                } label: {
                                    if track.id == session.selectedSecondarySubtitleTrackID {
                                        Label(track.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(track.displayName)
                                    }
                                }
                            }
                        }
                    }

                    if !session.externalSubtitleTracks.isEmpty {
                        Section("Local Subtitle Files") {
                            ForEach(session.externalSubtitleTracks) { extTrack in
                                Button {
                                    onUserInteraction()
                                    try? session.loadSecondaryExternalSubtitle(url: extTrack.url)
                                } label: {
                                    if session.secondaryExternalSubtitleURL?.standardizedFileURL == extTrack.url.standardizedFileURL {
                                        Label(extTrack.displayName, systemImage: "checkmark")
                                    } else {
                                        Text(extTrack.displayName)
                                    }
                                }
                            }
                        }
                    }

                    if let secLabel = session.secondaryGeneratedLabel {
                        Divider()
                        Label(secLabel, systemImage: "sparkles")
                    }

                    Divider()
                    Button("Load Secondary File…", action: onOpenSecondaryExternalSubtitle)
                }

                Menu("Subtitle Font") {
                    ForEach(SubtitleFontStyle.allCases) { style in
                        Button {
                            onUserInteraction()
                            session.setSubtitleFontStyle(style)
                        } label: {
                            if session.subtitleFontStyle == style {
                                Label(style.displayName, systemImage: "checkmark")
                            } else {
                                Text(style.displayName)
                            }
                        }
                    }
                }

                Menu("Subtitle Backdrop") {
                    ForEach(SubtitleBackgroundStyle.allCases) { bg in
                        Button {
                            onUserInteraction()
                            session.setSubtitleBackgroundStyle(bg)
                        } label: {
                            if session.subtitleBackgroundStyle == bg {
                                Label(bg.displayName, systemImage: "checkmark")
                            } else {
                                Text(bg.displayName)
                            }
                        }
                    }
                }

                Menu("Subtitle Size") {
                    ForEach([(0.85, "Small"), (1.0, "Default"), (1.25, "Large")], id: \.0) { scale, label in
                        Button {
                            onUserInteraction()
                            session.setSubtitleScale(Float(scale))
                        } label: {
                            if abs(session.subtitleScale - Float(scale)) < 0.05 {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }

                Menu("Subtitle Timing (\(String(format: "%+.1fs", session.subtitleDelay)))") {
                    Button("-0.2s (Earlier)") { session.adjustSubtitleDelay(-0.2) }
                    Button("+0.2s (Later)") { session.adjustSubtitleDelay(0.2) }
                    Button("Reset (0.0s)") { session.resetSubtitleDelay() }
                }

                Divider()

                Button {
                    onUserInteraction()
                    hudModel.pauseOnWordLookup.toggle()
                } label: {
                    if hudModel.pauseOnWordLookup {
                        Label("Auto-Pause on Word Lookup", systemImage: "checkmark")
                    } else {
                        Text("Auto-Pause on Word Lookup")
                    }
                }
            }

            if let chapters = session.metadata?.chapters, !chapters.isEmpty {
                Section("Chapters") {
                    ForEach(chapters) { ch in
                        Button {
                            onUserInteraction()
                            session.jumpToChapter(ch)
                        } label: {
                            let label = "\(formatTimestamp(ch.startTime))  \(ch.title)"
                            if session.currentChapter?.id == ch.id {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "captions.bubble")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.9))
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Audio, Subtitles & Chapters")
    }
}

private func formatRateLabel(_ rate: Double) -> String {
    rate == floor(rate) ? String(format: "%.0fx", rate) : String(format: "%.2gx", rate)
}

private struct PlaylistDrawerView: View {
    @Bindable var playlist: PlaylistManager
    let onSelect: (PlaylistItem) -> Void
    let onAddFiles: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Up Next")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Toggle("Auto", isOn: $playlist.autoAdvance)
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .foregroundStyle(.white.opacity(0.75))
                Button(action: onAddFiles) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(MetalIconButtonStyle(size: 24, cornerRadius: 6))
                .help("Add Files to Playlist")
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .buttonStyle(MetalIconButtonStyle(size: 24, cornerRadius: 6))
            }

            EtchedMetalDivider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    ForEach(playlist.items) { item in
                        let isCurrent = playlist.currentItem?.id == item.id
                        HStack(spacing: 8) {
                            Image(systemName: isCurrent ? "play.fill" : "film")
                                .font(.system(size: 10))
                                .foregroundStyle(isCurrent ? Color.accentColor : Color.white.opacity(0.45))
                                .frame(width: 14)
                            Text(item.title)
                                .font(.system(size: 12, weight: isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? .white : .white.opacity(0.82))
                                .lineLimit(1)
                            Spacer()
                            Button {
                                let removingCurrent = isCurrent
                                playlist.remove(id: item.id)
                                if removingCurrent, let next = playlist.currentItem {
                                    onSelect(next)
                                }
                            } label: {
                                Image(systemName: "minus.circle")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background {
                            if isCurrent {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(.white.opacity(0.14))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
                                    )
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            onSelect(item)
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 280)
        .frame(maxHeight: 390)
        .brushedMetalSurface(.panel, cornerRadius: 18, translucent: true)
    }
}

private struct MachinedVolumeSlider: View {
    @Binding var value: Double
    @State private var isHovering = false
    @State private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let progress = min(1.0, max(0.0, value))
            let knobSize: CGFloat = (isHovering || isDragging) ? 12 : 10

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(.clear)
                    .frame(height: 5)
                    .recessedMetalGroove(cornerRadius: 2.5)

                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color(white: 0.96), Color(white: 0.72)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: max(0, width * progress), height: 4)

                MachinedThumbKnob(diameter: knobSize, isActive: isHovering || isDragging)
                    .offset(x: max(0, min(width - knobSize, width * progress - knobSize * 0.5)))
            }
            .frame(height: 20)
            .contentShape(Rectangle())
            .onHover { isHovering = $0 }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { val in
                        isDragging = true
                        value = min(1.0, max(0.0, val.location.x / width))
                    }
                    .onEnded { val in
                        isDragging = false
                        value = min(1.0, max(0.0, val.location.x / width))
                    }
            )
        }
        .frame(height: 20)
    }
}

private struct ScrubTimelineRow: View {
    let session: MediaSession
    @Binding var showRemainingTime: Bool
    let preferPreviewBelow: Bool
    var showWaveform: Bool = true
    var onScrubbingChanged: ((Bool) -> Void)? = nil
    let onUserInteraction: () -> Void

    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var isHovering = false
    @State private var hoverProgress: Double = 0
    @State private var previewImage: NSImage?
    @State private var previewTimestamp: TimeInterval = 0

    var body: some View {
        HStack(spacing: 10) {
            TimelineElapsedLabel(session: session, isDragging: isDragging, dragProgress: dragProgress)

            GeometryReader { geo in
                let trackWidth = max(1, geo.size.width)
                let previewProgress = isDragging ? dragProgress : hoverProgress

                ZStack(alignment: .leading) {
                    if isHovering || isDragging {
                        HoverThumbnailPreviewCard(
                            session: session,
                            previewImage: previewImage,
                            progress: previewProgress
                        )
                        .position(
                            x: min(max(94, previewProgress * trackWidth), max(94, trackWidth - 94)),
                            y: preferPreviewBelow ? 94 : -66
                        )
                        .allowsHitTesting(false)
                    }

                    Capsule()
                        .fill(.clear)
                        .frame(height: (isHovering || isDragging) ? 7 : 5)
                        .recessedMetalGroove(cornerRadius: 3.5)

                    if showWaveform && !session.waveformEnvelope.buckets.isEmpty {
                        TimelineAudioWaveformLayer(
                            buckets: session.waveformEnvelope.buckets,
                            trackWidth: trackWidth,
                            maxHeight: (isHovering || isDragging) ? 14 : 10
                        )
                    }

                    TimelineABLoopLayer(
                        session: session,
                        trackWidth: trackWidth,
                        barHeight: (isHovering || isDragging) ? 7 : 5
                    )

                    TimelineProgressLayer(
                        session: session,
                        trackWidth: trackWidth,
                        barHeight: (isHovering || isDragging) ? 6 : 4,
                        knobSize: (isHovering || isDragging) ? 14 : 11,
                        isHovering: isHovering,
                        isDragging: isDragging,
                        dragProgress: dragProgress
                    )

                    TimelineChapterMarkersLayer(
                        session: session,
                        trackWidth: trackWidth,
                        markerHeight: (isHovering || isDragging) ? 8 : 6
                    )
                }
                .frame(height: 22)
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let location):
                        isHovering = true
                        let p = min(1.0, max(0.0, location.x / trackWidth))
                        hoverProgress = p
                        requestThumbnail(for: p * max(0.01, session.duration))
                    case .ended:
                        isHovering = false
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !isDragging {
                                isDragging = true
                                onScrubbingChanged?(true)
                            }
                            onUserInteraction()
                            let p = min(1.0, max(0.0, value.location.x / trackWidth))
                            dragProgress = p
                            requestThumbnail(for: p * max(0.01, session.duration))
                        }
                        .onEnded { value in
                            let p = min(1.0, max(0.0, value.location.x / trackWidth))
                            isDragging = false
                            onScrubbingChanged?(false)
                            onUserInteraction()
                            session.seek(to: p * max(0.01, session.duration))
                        }
                )
            }
            .frame(height: 22)
            .onDisappear {
                onScrubbingChanged?(false)
            }

            Button {
                showRemainingTime.toggle()
                onUserInteraction()
            } label: {
                TimelineDurationLabel(
                    session: session,
                    showRemainingTime: showRemainingTime,
                    isDragging: isDragging,
                    dragProgress: dragProgress
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func requestThumbnail(for seconds: TimeInterval) {
        let bucket = Int(max(0, seconds))
        let previousBucket = Int(max(0, previewTimestamp))
        guard (bucket != previousBucket && abs(seconds - previewTimestamp) > 0.25) || previewImage == nil else { return }
        previewTimestamp = seconds
        session.requestHoverThumbnail(at: seconds) { _, image in
            if let image {
                Task { @MainActor in
                    self.previewImage = image
                }
            }
        }
    }
}

private struct TimelineElapsedLabel: View {
    @Bindable var session: MediaSession
    let isDragging: Bool
    let dragProgress: Double

    var body: some View {
        let total = max(0.01, session.duration)
        let activeTime = isDragging ? dragProgress * total : session.currentTime
        Text(formatTimestamp(activeTime))
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.85))
            .frame(width: 56, alignment: .trailing)
    }
}

private struct TimelineDurationLabel: View {
    @Bindable var session: MediaSession
    let showRemainingTime: Bool
    let isDragging: Bool
    let dragProgress: Double

    private var durationText: String {
        let total = session.duration
        guard showRemainingTime else {
            return formatTimestamp(total)
        }
        let active = isDragging ? dragProgress * max(0.01, total) : session.currentTime
        return "-\(formatTimestamp(max(0, total - active)))"
    }

    var body: some View {
        Text(durationText)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.72))
            .frame(width: 60, alignment: .leading)
    }
}

private struct TimelineABLoopLayer: View {
    @Bindable var session: MediaSession
    let trackWidth: CGFloat
    let barHeight: CGFloat

    var body: some View {
        let total = session.duration
        if let a = session.loopStart, let b = session.loopEnd, total > 0 {
            let startR = min(1.0, max(0.0, a / total))
            let endR = min(1.0, max(startR, b / total))
            Capsule()
                .fill(Color.orange.opacity(0.85))
                .frame(width: max(3, (endR - startR) * trackWidth), height: barHeight)
                .offset(x: startR * trackWidth)
        }
    }
}

private struct TimelineProgressLayer: View {
    @Bindable var session: MediaSession
    let trackWidth: CGFloat
    let barHeight: CGFloat
    let knobSize: CGFloat
    let isHovering: Bool
    let isDragging: Bool
    let dragProgress: Double

    var body: some View {
        let total = max(0.01, session.duration)
        let activeTime = isDragging ? dragProgress * total : session.currentTime
        let activeProgress = min(1.0, max(0.0, activeTime / total))

        ZStack(alignment: .leading) {
            Capsule()
                .fill(
                    LinearGradient(
                        colors: [Color(white: 0.98), Color(white: 0.74)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .frame(width: max(0, trackWidth * activeProgress), height: barHeight)

            MachinedThumbKnob(diameter: knobSize, isActive: isHovering || isDragging)
                .offset(x: max(0, min(trackWidth - knobSize, trackWidth * activeProgress - knobSize * 0.5)))
        }
    }
}

private struct TimelineChapterMarkersLayer: View {
    @Bindable var session: MediaSession
    let trackWidth: CGFloat
    let markerHeight: CGFloat

    var body: some View {
        let total = session.duration
        if let chapters = session.metadata?.chapters, total > 0 {
            ForEach(chapters) { ch in
                let ratio = min(1.0, max(0.0, ch.startTime / total))
                if ratio > 0.01 && ratio < 0.99 {
                    Rectangle()
                        .fill(.black.opacity(0.8))
                        .frame(width: 2, height: markerHeight)
                        .offset(x: trackWidth * ratio - 1)
                }
            }
        }
    }
}

private struct HoverThumbnailPreviewCard: View {
    @Bindable var session: MediaSession
    let previewImage: NSImage?
    let progress: Double

    var body: some View {
        let previewTime = progress * max(0.01, session.duration)
        VStack(spacing: 4) {
            if let img = previewImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 176, height: 99)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            VStack(spacing: 1) {
                Text(formatTimestamp(previewTime))
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white)
                if let ch = session.chapter(at: previewTime) {
                    Text(ch.title)
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
        }
        .padding(6)
        .frame(width: 188)
        .brushedMetalSurface(.card, cornerRadius: 11, translucent: true)
    }
}

struct StatsOverlayView: View {
    @Bindable var session: MediaSession

    var body: some View {
        let stats = session.stats
        let scalingMode = session.scalingMode
        let aspectRatioMode = session.aspectRatioMode
        VStack(alignment: .leading, spacing: 6) {
            Text("APPLE SILICON PIPELINE")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(.white.opacity(0.7))

            EtchedMetalDivider()
                .padding(.bottom, 2)

            statRow("Decoder", stats.isHardwareDecode ? "VideoToolbox (Zero-Copy)" : "Software NEON")
            statRow("Video", "\(stats.videoCodec) • \(stats.width)x\(stats.height) • \(stats.bitDepth)-bit")
            statRow("Aspect", aspectRatioMode.shortName)
            statRow("Scaling", scalingMode.shortName)
            statRow("Color", stats.colorDescription)
            statRow("EDR Headroom", String(format: "%.2fx (%@)", stats.edrHeadroom, stats.isHDR ? "BT.2390" : "SDR"))
            statRow("FPS", String(format: "%.1f / %.1f src", stats.renderedFPS, stats.sourceFPS))
            statRow("Dropped", "\(stats.droppedFrames)")
            statRow("Audio", stats.audioCodec)
            statRow("A/V Sync", String(format: "%+.1f ms", stats.avSyncOffsetMs))
        }
        .padding(14)
        .brushedMetalSurface(.panel, cornerRadius: 14, translucent: true)
    }

    private func statRow(_ key: String, _ value: String) -> some View {
        HStack(spacing: 8) {
            Text(key)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.white.opacity(0.6))
                .frame(width: 90, alignment: .leading)
            Text(value)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.92))
        }
    }
}

private struct TimelineAudioWaveformLayer: View {
    let buckets: [Float]
    let trackWidth: CGFloat
    let maxHeight: CGFloat

    var body: some View {
        Canvas { context, size in
            guard !buckets.isEmpty, size.width > 8 else { return }
            let barStep: CGFloat = 2.5
            let barCount = max(1, Int(size.width / barStep))
            let midY = size.height * 0.5
            let strideRatio = Double(buckets.count) / Double(barCount)

            var path = Path()
            for i in 0..<barCount {
                let startIdx = min(buckets.count - 1, Int(Double(i) * strideRatio))
                let endIdx = min(buckets.count, max(startIdx + 1, Int(Double(i + 1) * strideRatio)))
                var peak: Float = 0
                for k in startIdx..<endIdx {
                    peak = max(peak, buckets[k])
                }
                let shaped = pow(Double(min(max(peak, 0.04), 1.0)), 0.72)
                let h = max(1.5, CGFloat(shaped) * maxHeight)
                let x = CGFloat(i) * barStep
                path.addRoundedRect(
                    in: CGRect(x: x, y: midY - h * 0.5, width: 1.5, height: h),
                    cornerSize: CGSize(width: 0.75, height: 0.75)
                )
            }
            context.fill(path, with: .color(.white.opacity(0.28)))
        }
        .frame(width: trackWidth, height: maxHeight + 2)
        .allowsHitTesting(false)
    }
}

private struct PendingTranslationRequest: Equatable {
    let id = UUID()
    let spokenLocale: String
    let sourceLanguage: String
    let targetLanguage: String
    let translateOnly: Bool
    let bilingualMode: Bool
    let saveSRT: Bool
    let startSeconds: TimeInterval
}

@Observable
@MainActor
private final class LiveAITranslationState {
    var activeRequest: PendingTranslationRequest?
    var configStorage: Any?

    func trigger(
        spokenLocale: String,
        sourceLang: String,
        targetLanguage: String,
        translateOnly: Bool,
        bilingualMode: Bool,
        saveSRT: Bool,
        startSeconds: TimeInterval
    ) {
        if #available(macOS 15.0, *) {
            let src = Locale.Language(identifier: sourceLang)
            let dst = Locale.Language(identifier: targetLanguage)
            var config = (configStorage as? TranslationSession.Configuration)
                ?? TranslationSession.Configuration(source: src, target: dst)
            if config.source == src && config.target == dst && configStorage != nil {
                config.invalidate()
            } else {
                config = TranslationSession.Configuration(source: src, target: dst)
            }
            activeRequest = PendingTranslationRequest(
                spokenLocale: spokenLocale,
                sourceLanguage: sourceLang,
                targetLanguage: targetLanguage,
                translateOnly: translateOnly,
                bilingualMode: bilingualMode,
                saveSRT: saveSRT,
                startSeconds: startSeconds
            )
            configStorage = config
        }
    }
}

private struct TranslationRunnerModifier: ViewModifier {
    var translationState: LiveAITranslationState
    let session: MediaSession
    let hudModel: HUDVisibilityModel

    func body(content: Content) -> some View {
        if #available(macOS 15.0, *) {
            content.modifier(AvailableTranslationRunner(
                translationState: translationState,
                session: session,
                hudModel: hudModel
            ))
        } else {
            content
        }
    }
}

@available(macOS 15.0, *)
private struct AvailableTranslationRunner: ViewModifier {
    @Bindable var translationState: LiveAITranslationState
    let session: MediaSession
    let hudModel: HUDVisibilityModel

    func body(content: Content) -> some View {
        let config = translationState.configStorage as? TranslationSession.Configuration

        content.translationTask(config) { translationSession in
            guard let req = translationState.activeRequest else { return }
            do {
                if req.translateOnly {
                    let sourceCues = try await session.prepareSourceCuesForTranslation()
                    session.setAIProgress(SubtitleAIProgress(stage: "Translating subtitles…", fraction: 0.0))
                    var translated: [SubtitleCue] = []
                    translated.reserveCapacity(sourceCues.count)
                    let totalCount = Double(max(1, sourceCues.count))

                    for (idx, orig) in sourceCues.enumerated() {
                        try Task.checkCancellation()
                        let resp = try await translationSession.translate(orig.text)
                        translated.append(SubtitleCue(
                            startTime: orig.startTime,
                            endTime: orig.endTime,
                            text: resp.targetText
                        ))
                        if idx % 3 == 0 || idx == sourceCues.count - 1 {
                            session.setAIProgress(SubtitleAIProgress(
                                stage: "Translating subtitles…",
                                fraction: Double(idx + 1) / totalCount
                            ))
                        }
                    }

                    let label: String
                    if req.bilingualMode {
                        label = session.applyTranslatedSecondaryCues(
                            translated,
                            sourceCues: sourceCues,
                            languageCode: req.targetLanguage,
                            saveSRT: req.saveSRT
                        )
                    } else {
                        label = session.applyGeneratedOrTranslatedCues(
                            translated,
                            languageCode: req.targetLanguage,
                            isTranslation: true,
                            saveSRT: req.saveSRT
                        )
                    }
                    await MainActor.run {
                        hudModel.showToast("Ready: \(label)")
                    }
                } else {
                    guard let mediaURL = session.metadata?.url else { return }
                    let audioIdx = session.selectedAudioTrackID
                    let gen = session.configureLiveAIMetadata(
                        speechLocaleID: req.spokenLocale,
                        targetLanguage: req.targetLanguage,
                        bilingualMode: req.bilingualMode,
                        saveSRT: req.saveSRT,
                        startSeconds: req.startSeconds
                    )
                    let localizedTarget = Locale.current.localizedString(forIdentifier: req.targetLanguage) ?? req.targetLanguage
                    let label = req.bilingualMode ? "Bilingual (\(localizedTarget))" : "Live AI (\(localizedTarget))"
                    session.setAIProgress(SubtitleAIProgress(stage: "Live AI Translation (\(localizedTarget))", fraction: nil))

                    var finalizedSource: [SubtitleCue] = []
                    var finalizedTranslated: [SubtitleCue] = []
                    var lastVolatileTranslateTime = Date.distantPast
                    var lastVolatileSourceText = ""

                    let stream = SubtitleAIService.liveSubtitleStream(
                        from: mediaURL,
                        audioStreamIndex: audioIdx,
                        startSeconds: req.startSeconds,
                        localeIdentifier: req.spokenLocale,
                        maxAheadSeconds: {
                            session.currentLiveMediaTime() + 25.0
                        }
                    )

                    for try await event in stream {
                        try Task.checkCancellation()
                        guard session.isCurrentLiveGeneration(gen) else { break }

                        switch event {
                        case .volatile(let vCue):
                            let now = Date()
                            if vCue.text != lastVolatileSourceText,
                               now.timeIntervalSince(lastVolatileTranslateTime) >= 0.35 {
                                lastVolatileTranslateTime = now
                                lastVolatileSourceText = vCue.text
                                if let resp = try? await translationSession.translate(vCue.text) {
                                    let translatedVolatile = SubtitleCue(
                                        startTime: vCue.startTime,
                                        endTime: vCue.endTime,
                                        text: resp.targetText
                                    )
                                    if req.bilingualMode {
                                        session.applyLiveBilingualUpdate(
                                            primaryFinalized: finalizedSource,
                                            primaryVolatile: [vCue],
                                            secondaryFinalized: finalizedTranslated,
                                            secondaryVolatile: [translatedVolatile],
                                            label: label,
                                            generation: gen
                                        )
                                    } else {
                                        session.applyLiveSubtitleUpdate(
                                            finalized: finalizedTranslated,
                                            volatile: [translatedVolatile],
                                            label: label,
                                            generation: gen
                                        )
                                    }
                                }
                            }

                        case .finalized(let newCues):
                            lastVolatileSourceText = ""
                            if req.bilingualMode {
                                finalizedSource.append(contentsOf: newCues)
                            }
                            for orig in newCues {
                                try Task.checkCancellation()
                                let resp = try await translationSession.translate(orig.text)
                                finalizedTranslated.append(SubtitleCue(
                                    startTime: orig.startTime,
                                    endTime: orig.endTime,
                                    text: resp.targetText
                                ))
                            }
                            if req.bilingualMode {
                                session.applyLiveBilingualUpdate(
                                    primaryFinalized: finalizedSource,
                                    primaryVolatile: [],
                                    secondaryFinalized: finalizedTranslated,
                                    secondaryVolatile: [],
                                    label: label,
                                    generation: gen
                                )
                            } else {
                                session.applyLiveSubtitleUpdate(
                                    finalized: finalizedTranslated,
                                    volatile: [],
                                    label: label,
                                    generation: gen
                                )
                            }
                        }
                    }

                    if session.isCurrentLiveGeneration(gen), !finalizedTranslated.isEmpty {
                        if req.bilingualMode {
                            _ = session.applyGeneratedOrTranslatedCues(
                                finalizedSource,
                                languageCode: req.spokenLocale,
                                isTranslation: false,
                                saveSRT: false
                            )
                            _ = session.applyTranslatedSecondaryCues(
                                finalizedTranslated,
                                sourceCues: finalizedSource,
                                languageCode: req.targetLanguage,
                                saveSRT: req.saveSRT
                            )
                        } else {
                            _ = session.applyGeneratedOrTranslatedCues(
                                finalizedTranslated,
                                languageCode: req.targetLanguage,
                                isTranslation: true,
                                saveSRT: req.saveSRT
                            )
                        }
                    }
                    session.finishLiveAI()
                }
            } catch is CancellationError {
                await MainActor.run {
                    if translationState.activeRequest?.id == req.id {
                        session.setAIProgress(nil)
                    }
                }
            } catch {
                await MainActor.run {
                    if translationState.activeRequest?.id == req.id {
                        session.finishLiveAI()
                        hudModel.showToast(error.localizedDescription)
                    }
                }
            }
            await MainActor.run {
                if translationState.activeRequest?.id == req.id {
                    translationState.activeRequest = nil
                    translationState.configStorage = nil
                }
            }
        }
    }
}

private struct AISubtitleGeneratorCard: View {
    let session: MediaSession
    let translateOnlyDefault: Bool
    let onStart: (_ spokenLocale: String, _ targetLang: String?, _ translateOnly: Bool, _ bilingualMode: Bool, _ saveSRT: Bool) -> Void
    let onCancel: () -> Void

    @State private var speechLocales: [LanguageOption] = []
    @State private var translationTargets: [LanguageOption] = []
    @State private var selectedSpeechLocale: String = "en-US"
    @State private var selectedTranslationSource: String = "en"
    @State private var selectedTargetLang: String = ""
    @State private var translateOnly: Bool = false
    @State private var bilingualMode: Bool = false
    @State private var saveSRTFile: Bool = true
    @State private var isLoadingLocales: Bool = true

    private var hasSameSourceAndTarget: Bool {
        guard translateOnly, !selectedTargetLang.isEmpty else { return false }
        return Locale.Language(identifier: selectedTranslationSource).minimalIdentifier
            == Locale.Language(identifier: selectedTargetLang).minimalIdentifier
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("On-Device AI Subtitles", systemImage: "sparkles")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }

            Text("Runs locally on Apple Silicon Neural Engine — no internet upload.")
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.68))

            if session.hasTranslatableTextSubtitles {
                Picker("Mode", selection: $translateOnly) {
                    Text("Transcribe Audio").tag(false)
                    Text("Translate Existing Subtitles").tag(true)
                }
                .pickerStyle(.segmented)
            }

            if isLoadingLocales {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading Apple Silicon language packs…")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.75))
                }
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(translateOnly ? "Source Language" : "Spoken Audio")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 115, alignment: .leading)
                        if translateOnly {
                            Picker("", selection: $selectedTranslationSource) {
                                ForEach(translationTargets) { lang in
                                    Text(lang.displayName).tag(lang.id)
                                }
                            }
                            .labelsHidden()
                        } else {
                            Picker("", selection: $selectedSpeechLocale) {
                                ForEach(speechLocales) { loc in
                                    Text(loc.isInstalled ? "\(loc.displayName) ✓" : loc.displayName)
                                        .tag(loc.id)
                                }
                            }
                            .labelsHidden()
                        }
                    }

                    HStack {
                        Text("Subtitle Output")
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.8))
                            .frame(width: 115, alignment: .leading)
                        Picker("", selection: $selectedTargetLang) {
                            if !translateOnly {
                                Text("Original Spoken Language").tag("")
                            }
                            ForEach(translationTargets) { lang in
                                Text(lang.isInstalled ? "\(lang.displayName) ✓" : lang.displayName)
                                    .tag(lang.id)
                            }
                        }
                        .labelsHidden()
                    }

                    if translateOnly || !selectedTargetLang.isEmpty {
                        Toggle("Keep Original + Add Secondary (Bilingual)", isOn: $bilingualMode)
                            .font(.system(size: 12))
                            .foregroundStyle(.white.opacity(0.85))
                    }

                    Toggle("Save .srt file beside video", isOn: $saveSRTFile)
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                Button(translateOnly ? "Translate" : "Generate Subtitles") {
                    let target = selectedTargetLang.isEmpty ? nil : selectedTargetLang
                    let src = translateOnly ? selectedTranslationSource : selectedSpeechLocale
                    onStart(src, target, translateOnly, bilingualMode && target != nil, saveSRTFile)
                }
                .buttonStyle(MetalActionButtonStyle(prominent: true))
                .disabled(isLoadingLocales || (translateOnly && (selectedTargetLang.isEmpty || hasSameSourceAndTarget)))
            }
        }
        .padding(20)
        .frame(width: 416)
        .brushedMetalSurface(.panel, cornerRadius: 18, translucent: true)
        .task {
            translateOnly = translateOnlyDefault && session.hasTranslatableTextSubtitles
            let speech = await SubtitleAIService.supportedTranscriptionLocales()
            let subLang = session.metadata?.subtitleTracks.first(where: { $0.id == session.selectedSubtitleTrackID })?.language
            let initialSource = subLang.map { Locale.Language(identifier: $0).minimalIdentifier } ?? "en"
            let targets = await SubtitleAIService.supportedTranslationTargets(from: initialSource)
            speechLocales = speech
            translationTargets = targets
            if let matchedSrc = targets.first(where: { $0.id == initialSource }) {
                selectedTranslationSource = matchedSrc.id
            } else if let en = targets.first(where: { $0.id == "en" }) ?? targets.first {
                selectedTranslationSource = en.id
            }
            if let preferred = speech.first(where: { $0.id == "en-US" || $0.id == "en_US" }) {
                selectedSpeechLocale = preferred.id
            } else if let first = speech.first {
                selectedSpeechLocale = first.id
            }
            if translateOnly {
                if let picked = targets.first(where: { $0.id != selectedTranslationSource && $0.id == "es" })
                    ?? targets.first(where: { $0.id != selectedTranslationSource })
                    ?? targets.first {
                    selectedTargetLang = picked.id
                }
            }
            isLoadingLocales = false
        }
        .onChange(of: translateOnly) { _, isTranslateOnly in
            if isTranslateOnly, selectedTargetLang.isEmpty || hasSameSourceAndTarget {
                if let picked = translationTargets.first(where: { $0.id != selectedTranslationSource && $0.id == "es" })
                    ?? translationTargets.first(where: { $0.id != selectedTranslationSource }) {
                    selectedTargetLang = picked.id
                }
            }
        }
        .onChange(of: selectedTranslationSource) { _, newSource in
            Task {
                let updated = await SubtitleAIService.supportedTranslationTargets(from: newSource)
                await MainActor.run {
                    translationTargets = updated
                }
            }
        }
    }
}

private struct IdleLandingView: View {
    let recentFiles: [MediaHistoryEntry]
    let availableHeight: CGFloat
    @Binding var thumbnails: [String: NSImage]
    let onOpenFile: () -> Void
    let onOpenRecent: (URL, Bool) -> Void
    let onRemoveRecent: (String) -> Void
    let onClearRecents: () -> Void
    let onShowShortcuts: () -> Void

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let fmt = RelativeDateTimeFormatter()
        fmt.unitsStyle = .abbreviated
        return fmt
    }()

    private var visibleRecents: [MediaHistoryEntry] {
        Array(recentFiles.prefix(12))
    }

    private var taskKey: [String] {
        visibleRecents.map(Self.thumbnailCacheKey(for:))
    }

    var body: some View {
        Group {
            if visibleRecents.isEmpty {
                emptyHeroCard
            } else {
                recentGalleryCard
            }
        }
        .padding(24)
        .task(id: taskKey) {
            await loadMissingThumbnails(for: visibleRecents)
        }
    }

    private var emptyHeroCard: some View {
        VStack(spacing: 18) {
            Image(systemName: "film.stack")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 68, height: 68)
                .brushedMetalSurface(.raised, cornerRadius: 18, translucent: false)

            Text("Luma")
                .font(.system(size: 28, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)

            Text("Drop any video, MKV, HDR10, AV1, or subtitle file here")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.65))

            Button(action: onOpenFile) {
                Label("Open Media File…", systemImage: "folder")
            }
            .buttonStyle(MetalActionButtonStyle(prominent: true))

            shortcutFooter
                .padding(.top, 8)
        }
        .padding(34)
        .brushedMetalSurface(.panel, cornerRadius: 24, translucent: false)
    }

    private var recentGalleryCard: some View {
        let maxGridHeight = max(160, availableHeight - 220)

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 13) {
                Image(systemName: "film.stack")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.white.opacity(0.92))
                    .frame(width: 42, height: 42)
                    .brushedMetalSurface(.raised, cornerRadius: 11, translucent: false, showsShadow: false)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Luma")
                        .font(.system(size: 20, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("Drop any video, MKV, HDR10, AV1, or subtitle file here")
                        .font(.system(size: 12))
                        .foregroundStyle(.white.opacity(0.62))
                        .lineLimit(1)
                }

                Spacer(minLength: 12)

                Button(action: onOpenFile) {
                    Label("Open Media File…", systemImage: "folder")
                }
                .buttonStyle(MetalActionButtonStyle(prominent: true))
            }

            EtchedMetalDivider()

            HStack {
                Label("Recently Opened", systemImage: "clock.arrow.circlepath")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.84))
                Spacer()
                Button("Clear", action: onClearRecents)
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.small)
                    .help("Clear Recent Files History")
            }

            ViewThatFits(in: .vertical) {
                recentGrid
                ScrollView(.vertical, showsIndicators: true) {
                    recentGrid
                        .padding(.trailing, 4)
                }
                .frame(maxHeight: maxGridHeight)
            }

            if availableHeight >= 450 {
                shortcutFooter
                    .frame(maxWidth: .infinity)
                    .padding(.top, 2)
            }
        }
        .padding(24)
        .frame(maxWidth: 780)
        .brushedMetalSurface(.panel, cornerRadius: 24, translucent: false)
    }

    private var recentGrid: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 195, maximum: 245), spacing: 12)],
            spacing: 12
        ) {
            ForEach(visibleRecents) { entry in
                let cacheKey = Self.thumbnailCacheKey(for: entry)
                RecentFileCardView(
                    entry: entry,
                    thumbnail: thumbnails[cacheKey],
                    relativeDate: Self.relativeDateString(for: entry.updatedAt),
                    onOpen: onOpenRecent,
                    onRemove: { onRemoveRecent(entry.fileKey) }
                )
            }
        }
    }

    private var shortcutFooter: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 14) {
                shortcutChip(key: "Space", label: "Play/Pause")
                shortcutChip(key: ", / .", label: "Frame Step")
                shortcutChip(key: "L", label: "A-B Loop")
                shortcutChip(key: "R", label: "Aspect")
                shortcutChip(key: "I", label: "Stats")
                Button(action: onShowShortcuts) {
                    shortcutChip(key: "⌘/", label: "All Shortcuts")
                }
                .buttonStyle(.plain)
                .help("View All Keyboard Shortcuts (⌘/)")
            }
            HStack(spacing: 12) {
                shortcutChip(key: "Space", label: "Play/Pause")
                shortcutChip(key: "R", label: "Aspect")
                Button(action: onShowShortcuts) {
                    shortcutChip(key: "⌘/", label: "Shortcuts")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func shortcutChip(key: String, label: String) -> some View {
        HStack(spacing: 5) {
            Text(key)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 6)
                .padding(.vertical, 2.5)
                .brushedMetalSurface(.recessed, cornerRadius: 5, translucent: false, showsShadow: false)
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.62))
        }
        .foregroundStyle(.white.opacity(0.88))
    }

    private static func previewTimestamp(for entry: MediaHistoryEntry) -> TimeInterval {
        let rawTarget: TimeInterval
        if entry.hasResumePosition {
            rawTarget = entry.lastPosition
        } else if entry.duration > 12.0 {
            rawTarget = min(entry.duration * 0.12, 45.0)
        } else if entry.duration > 2.0 {
            rawTarget = entry.duration * 0.25
        } else {
            rawTarget = 0.5
        }
        if entry.duration > 2.0 {
            return min(rawTarget, max(0, entry.duration - 2.0))
        }
        return max(0, rawTarget)
    }

    private static func thumbnailCacheKey(for entry: MediaHistoryEntry) -> String {
        "\(entry.fileKey)#\(Int(previewTimestamp(for: entry).rounded(.down)))"
    }

    private static func relativeDateString(for date: Date) -> String {
        if abs(date.timeIntervalSinceNow) < 45 {
            return "Just now"
        }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    @MainActor
    private func loadMissingThumbnails(for entries: [MediaHistoryEntry]) async {
        for entry in entries {
            if Task.isCancelled { return }
            let url = entry.url
            guard url.isFileURL else { continue }
            let ext = url.pathExtension.lowercased()
            guard !PlaylistManager.audioExtensions.contains(ext) else { continue }

            let key = Self.thumbnailCacheKey(for: entry)
            if thumbnails[key] != nil { continue }

            let timestamp = Self.previewTimestamp(for: entry)
            let image: NSImage? = await Task.detached(priority: .utility) {
                if Task.isCancelled { return nil }
                return ThumbnailGenerator().generateSync(url: url, at: timestamp, targetWidth: 320)
            }.value

            if Task.isCancelled { return }
            if let image {
                thumbnails[key] = image
            }
        }
    }
}

private struct RecentFileCardView: View {
    let entry: MediaHistoryEntry
    let thumbnail: NSImage?
    let relativeDate: String
    let onOpen: (URL, Bool) -> Void
    let onRemove: () -> Void

    @State private var isHovering = false

    private var isAudioFile: Bool {
        PlaylistManager.audioExtensions.contains(entry.url.pathExtension.lowercased())
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Button {
                onOpen(entry.url, true)
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    ZStack(alignment: .bottom) {
                        Color.black.opacity(0.42)
                            .aspectRatio(16.0 / 9.0, contentMode: .fit)
                            .overlay {
                                if let thumbnail {
                                    Image(nsImage: thumbnail)
                                        .resizable()
                                        .scaledToFill()
                                } else {
                                    Image(systemName: isAudioFile ? "music.note" : "film")
                                        .font(.system(size: 22, weight: .light))
                                        .foregroundStyle(.white.opacity(0.4))
                                }
                            }
                            .overlay {
                                if isHovering {
                                    Color.black.opacity(0.22)
                                    Image(systemName: "play.circle.fill")
                                        .font(.system(size: 28))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .shadow(color: .black.opacity(0.5), radius: 6)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(spacing: 0) {
                            HStack {
                                Spacer()
                                if entry.duration > 0 {
                                    Text(formatTimestamp(entry.duration))
                                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.95))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                                        .padding(6)
                                }
                            }

                            if entry.hasResumePosition && entry.progressFraction > 0 {
                                GeometryReader { geo in
                                    ZStack(alignment: .leading) {
                                        Rectangle()
                                            .fill(.white.opacity(0.25))
                                        Rectangle()
                                            .fill(Color.accentColor)
                                            .frame(width: max(4, geo.size.width * entry.progressFraction))
                                    }
                                }
                                .frame(height: 3)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [.black.opacity(0.72), .white.opacity(0.18)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 1
                            )
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.displayTitle)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.95))
                            .lineLimit(1)
                            .truncationMode(.middle)

                        Text(subtitleText)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 2)
                }
                .padding(8)
                .brushedMetalSurface(.card, cornerRadius: 12, translucent: false, highlighted: isHovering, showsShadow: false)
            }
            .buttonStyle(.plain)

            if isHovering {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white.opacity(0.92), .black.opacity(0.7))
                }
                .buttonStyle(.plain)
                .padding(12)
                .help("Remove from Recent")
                .transition(.opacity)
            }
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .help(entry.url.path)
        .contextMenu {
            Button(entry.hasResumePosition ? "Resume Playback" : "Play") {
                onOpen(entry.url, true)
            }
            if entry.hasResumePosition {
                Button("Play from Beginning") {
                    onOpen(entry.url, false)
                }
            }
            if entry.url.isFileURL {
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                }
            }
            Divider()
            Button("Remove from Recent", role: .destructive) {
                onRemove()
            }
        }
    }

    private var subtitleText: String {
        if entry.hasResumePosition {
            return "Resume \(formatTimestamp(entry.lastPosition)) · \(relativeDate)"
        }
        let folder = entry.parentFolderName
        return folder.isEmpty ? relativeDate : "\(folder) · \(relativeDate)"
    }
}

private func formatTimestamp(_ seconds: TimeInterval) -> String {
    let total = max(0, Int(seconds.rounded(.down)))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 {
        return String(format: "%d:%02d:%02d", h, m, s)
    }
    return String(format: "%02d:%02d", m, s)
}
