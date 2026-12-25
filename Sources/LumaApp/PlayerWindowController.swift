import AppKit
import LumaCore
import Observation
import SwiftUI
import UniformTypeIdentifiers

@Observable
@MainActor
final class HUDVisibilityModel {
    var isHUDVisible: Bool = true
    var showStatsOverlay: Bool = false
    var showColorScopes: Bool = false
    var isFullscreen: Bool = false
    var isPlaylistVisible: Bool = false
    var isPiPActive: Bool = false
    var showAISubtitleSheet: Bool = false
    var showSubtitleSearch: Bool = false
    var showExportSheet: Bool = false
    var showWatchPartyPopover: Bool = false
    var showWaveform: Bool = true
    var activePopoverCount: Int = 0
    var isScrubbingTimeline: Bool = false
    var pauseOnWordLookup: Bool = (UserDefaults.standard.object(forKey: "luma.pauseOnWordLookup") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(pauseOnWordLookup, forKey: "luma.pauseOnWordLookup") }
    }
    var toastMessage: String?

    private var toastWorkItem: DispatchWorkItem?

    func showToast(_ message: String, duration: TimeInterval = 2.0) {
        toastWorkItem?.cancel()
        toastMessage = message
        let work = DispatchWorkItem { [weak self] in
            self?.toastMessage = nil
        }
        toastWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    func cancelToast() {
        toastWorkItem?.cancel()
        toastWorkItem = nil
    }
}

@MainActor
private final class DropHostingView<Content: View>: NSHostingView<Content> {
    var onFilesDropped: (([URL]) -> Void)?
    var hudFrameTopLeft: CGRect = .zero

    override var mouseDownCanMoveWindow: Bool {
        guard let event = window?.currentEvent, hudFrameTopLeft != .zero else { return true }
        let localPt = convert(event.locationInWindow, from: nil)
        let topLeftPt = isFlipped ? localPt : NSPoint(x: localPt.x, y: bounds.height - localPt.y)
        return !hudFrameTopLeft.contains(topLeftPt)
    }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        registerForDraggedTypes([.fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractURLs(sender).isEmpty ? [] : .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = extractURLs(sender)
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    private func extractURLs(_ info: NSDraggingInfo) -> [URL] {
        let items = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL]
        return items ?? []
    }
}

@MainActor
final class PlayerWindowController: NSWindowController, NSWindowDelegate {
    let session = MediaSession()
    let playlist = PlaylistManager()
    let hudModel = HUDVisibilityModel()
    var onShowKeyboardShortcuts: (() -> Void)?

    private var videoView: MetalPlayerNSView!
    private var hudHostView: DropHostingView<FloatingHUDView>!
    private var hideHUDWorkItem: DispatchWorkItem?
    private var keyMonitor: Any?
    private var trackingArea: NSTrackingArea?
    private var savedNormalWindowFrame: NSRect?
    private var areWindowButtonsHidden = false
    private var hasUserResizedWindow = false
    private var pendingPiPAfterFullscreenExit = false
    private let lifecycleQueue = DispatchQueue(label: "com.luma.player.lifecycle", qos: .userInitiated)
    private var openRequestCounter: UInt64 = 0

    init() {
        let visibleFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaultWidth = min(1200, max(860, visibleFrame.width * 0.72))
        let defaultHeight = min(720, max(520, defaultWidth * (9.0 / 16.0)))
        let initialRect = NSRect(x: 0, y: 0, width: defaultWidth, height: defaultHeight)

        let window = NSWindow(
            contentRect: initialRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Luma"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isMovableByWindowBackground = true
        window.minSize = NSSize(width: 640, height: 360)
        window.collectionBehavior = [.fullScreenPrimary, .managed]
        window.center()

        super.init(window: window)
        window.delegate = self

        session.onPlaybackEnded = { [weak self] in
            DispatchQueue.main.async { [weak self] in
                self?.handlePlaybackEnded()
            }
        }

        setupContentViews()
        installKeyboardMonitor()
        installMouseTracking()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var recentHistoryEntries: [MediaHistoryEntry] {
        session.historyStore.recentEntries(limit: 10)
    }

    private static let subtitleExtensions: Set<String> = ["srt", "vtt", "ass", "ssa"]

    func openMedia(urls: [URL], restoreHistory: Bool = true) {
        let validURLs = urls.filter { url in
            guard url.isFileURL else { return true }
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
        }
        guard let first = validURLs.first else { return }

        if validURLs.count == 1 {
            let ext = first.pathExtension.lowercased()
            if Self.subtitleExtensions.contains(ext) {
                if session.metadata != nil {
                    do {
                        try session.loadExternalSubtitle(url: first)
                        showToast("Added subtitle: \(first.lastPathComponent)")
                    } catch {
                        showToast("Couldn't open subtitle: \(error.localizedDescription)")
                    }
                } else {
                    showToast("Open a video first before adding subtitles")
                }
                revealHUDTemporarily()
                return
            }
            if first.isFileURL {
                NSDocumentController.shared.noteNewRecentDocumentURL(first)
            }
            playlist.loadFromSingleURLAsync(first)
            playURL(first, restoreHistory: restoreHistory)
        } else {
            let mediaURLs = validURLs.filter { !Self.subtitleExtensions.contains($0.pathExtension.lowercased()) }
            let subURLs = validURLs.filter { Self.subtitleExtensions.contains($0.pathExtension.lowercased()) }
            if let firstMedia = mediaURLs.first {
                if firstMedia.isFileURL {
                    NSDocumentController.shared.noteNewRecentDocumentURL(firstMedia)
                }
                playlist.setQueue(urls: mediaURLs, startAt: 0)
                playURL(firstMedia, restoreHistory: restoreHistory, companionSubtitleURL: subURLs.first)
            } else if let sub = subURLs.first {
                if session.metadata != nil {
                    do {
                        try session.loadExternalSubtitle(url: sub)
                        showToast("Added subtitle: \(sub.lastPathComponent)")
                    } catch {
                        showToast("Couldn't open subtitle: \(error.localizedDescription)")
                    }
                } else {
                    showToast("Open a video first before adding subtitles")
                }
                revealHUDTemporarily()
            }
        }
    }

    func openMedia(url: URL, restoreHistory: Bool = true) {
        openMedia(urls: [url], restoreHistory: restoreHistory)
    }

    func playPlaylistItem(_ item: PlaylistItem) {
        guard let selected = playlist.select(item: item) else { return }
        playURL(selected.url)
    }

    func playNextInPlaylist() {
        guard let next = playlist.advanceToNext() else { return }
        playURL(next.url)
    }

    func playPreviousInPlaylist() {
        guard let prev = playlist.advanceToPrevious() else { return }
        playURL(prev.url)
    }

    private func playURL(_ url: URL, restoreHistory: Bool = true, companionSubtitleURL: URL? = nil) {
        hudModel.showAISubtitleSheet = false
        hudModel.showSubtitleSearch = false
        hudModel.showExportSheet = false
        hudModel.showWatchPartyPopover = false
        revealHUDTemporarily()
        openRequestCounter &+= 1
        let requestID = openRequestCounter
        window?.title = url.isFileURL ? url.lastPathComponent : url.absoluteString
        window?.representedURL = url.isFileURL ? url : nil
        let activeSession = session
        let expectedGeneration = activeSession.beginOpenRequest()
        lifecycleQueue.async { [weak self] in
            activeSession.open(
                url: url,
                autoPlay: true,
                restoreHistory: restoreHistory,
                expectedGeneration: expectedGeneration
            )
            DispatchQueue.main.async { [weak self] in
                guard let self, self.openRequestCounter == requestID else { return }
                if let subURL = companionSubtitleURL, activeSession.metadata != nil {
                    try? activeSession.loadExternalSubtitle(url: subURL)
                }
                self.updateWindowTitle()
                self.adaptWindowAspectRatioIfNeeded()
                if restoreHistory, activeSession.currentTime > 3.0 {
                    self.showToast("Resumed at \(Self.formatShortTime(activeSession.currentTime))")
                }
                self.revealHUDTemporarily()
            }
        }
    }

    private func updateWindowTitle() {
        guard let win = window else { return }
        if let metadata = session.metadata {
            win.title = metadata.displayName
            win.representedURL = metadata.url.isFileURL ? metadata.url : nil
        } else {
            win.title = "Luma"
            win.representedURL = nil
        }
    }

    private func handlePlaybackEnded() {
        guard playlist.autoAdvance, let next = playlist.advanceToNext() else { return }
        showToast("Up Next: \(next.title)")
        playURL(next.url)
    }

    func presentOpenPanel(appendToPlaylist: Bool = false) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.movie, .audiovisualContent, .audio, .item]
        panel.message = appendToPlaylist ? "Choose files to add to your playlist" : "Choose a video or sound file to play"

        let handler: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            if appendToPlaylist {
                self?.playlist.append(urls: panel.urls)
            } else {
                self?.openMedia(urls: panel.urls)
            }
        }

        if let win = window {
            panel.beginSheetModal(for: win, completionHandler: handler)
        } else {
            handler(panel.runModal())
        }
    }

    func presentSubtitleOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "vtt"),
            UTType(filenameExtension: "ass"),
            UTType(filenameExtension: "ssa")
        ].compactMap { $0 }
        guard let win = window else { return }
        panel.beginSheetModal(for: win) { [weak self] response in
            guard let self else { return }
            if response == .OK, let url = panel.url {
                do {
                    try self.session.loadExternalSubtitle(url: url)
                    self.showToast("Added subtitle: \(url.lastPathComponent)")
                } catch {
                    self.showToast("Couldn't open subtitle: \(error.localizedDescription)")
                }
                self.revealHUDTemporarily()
            }
        }
    }

    func togglePictureInPicture() {
        guard let win = window else { return }
        if !hudModel.isPiPActive && hudModel.isFullscreen {
            pendingPiPAfterFullscreenExit = true
            win.toggleFullScreen(nil)
            return
        }

        if !hudModel.isPiPActive {
            guard session.metadata != nil else { return }
            savedNormalWindowFrame = win.frame
            hudModel.isPiPActive = true
            hudModel.isPlaylistVisible = false
            hudModel.showStatsOverlay = false
            hudModel.showColorScopes = false
            hudModel.showSubtitleSearch = false
            hudModel.showExportSheet = false
            hudModel.showAISubtitleSheet = false
            hudModel.showWatchPartyPopover = false

            let screenFrame = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let aspect: CGFloat
            if let fixed = session.aspectRatioMode.fixedAspectRatio {
                aspect = CGFloat(fixed)
            } else if let vTrack = session.metadata?.videoTracks.first(where: { $0.id == session.selectedVideoTrackID })
                ?? session.metadata?.videoTracks.first,
                vTrack.width > 0, vTrack.height > 0 {
                aspect = CGFloat(vTrack.width) / CGFloat(vTrack.height)
            } else {
                aspect = 16.0 / 9.0
            }

            let pipWidth: CGFloat = 420
            let pipHeight = min(360, max(180, pipWidth / max(0.35, aspect)))
            win.minSize = NSSize(width: 280, height: 160)
            win.level = .floating
            win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            setWindowButtonsHidden(true)

            let pipFrame = NSRect(
                x: screenFrame.maxX - pipWidth - 24,
                y: screenFrame.minY + 24,
                width: pipWidth,
                height: pipHeight
            )
            win.setFrame(pipFrame, display: true, animate: true)
        } else {
            hudModel.isPiPActive = false
            win.level = .normal
            win.collectionBehavior = [.fullScreenPrimary, .managed]
            win.minSize = NSSize(width: 640, height: 360)
            setWindowButtonsHidden(false)
            if let restore = savedNormalWindowFrame {
                win.setFrame(restore, display: true, animate: true)
            }
            revealHUDTemporarily()
        }
    }

    func captureScreenshotWithToast() {
        guard session.metadata != nil else { return }
        if let saved = session.captureScreenshot() {
            showToast("Saved screenshot: \(saved.lastPathComponent)")
        } else {
            showToast("Unable to capture screenshot")
        }
    }

    private func setupContentViews() {
        guard let contentView = window?.contentView else { return }

        videoView = MetalPlayerNSView(session: session) { [weak self] droppedURL in
            self?.openMedia(url: droppedURL)
        }
        videoView.shouldCaptureScopes = { [weak self] in
            self?.hudModel.showColorScopes ?? false
        }
        videoView.onPauseForWordLookup = { [weak self] in
            guard let self, self.hudModel.pauseOnWordLookup else { return }
            if self.session.state == .playing {
                self.session.pause()
            }
        }
        videoView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(videoView)

        let hudView = FloatingHUDView(
            session: session,
            playlist: playlist,
            hudModel: hudModel,
            onOpenFile: { [weak self] in self?.presentOpenPanel(appendToPlaylist: false) },
            onOpenRecentFile: { [weak self] url, restoreHistory in
                self?.openMedia(url: url, restoreHistory: restoreHistory)
            },
            onAddToPlaylist: { [weak self] in self?.presentOpenPanel(appendToPlaylist: true) },
            onSelectPlaylistItem: { [weak self] item in self?.playPlaylistItem(item) },
            onOpenExternalSubtitle: { [weak self] in self?.presentSubtitleOpenPanel() },
            onOpenSecondaryExternalSubtitle: { [weak self] in self?.openSecondaryExternalSubtitlePanel() },
            onToggleFullscreen: { [weak self] in self?.toggleFullscreen() },
            onTogglePiP: { [weak self] in self?.togglePictureInPicture() },
            onCaptureScreenshot: { [weak self] in self?.captureScreenshotWithToast() },
            onUserInteraction: { [weak self] in self?.revealHUDTemporarily() },
            onSelectAspectRatio: { [weak self] mode in self?.setAspectRatioMode(mode) },
            onShowShortcuts: { [weak self] in self?.onShowKeyboardShortcuts?() },
            onHUDFrameChanged: { [weak self] rect in
                self?.hudHostView?.hudFrameTopLeft = rect
            }
        )

        hudHostView = DropHostingView(rootView: hudView)
        hudHostView.sizingOptions = []
        hudHostView.onFilesDropped = { [weak self] urls in
            self?.openMedia(urls: urls)
        }
        hudHostView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(hudHostView)

        NSLayoutConstraint.activate([
            videoView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            videoView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            videoView.topAnchor.constraint(equalTo: contentView.topAnchor),
            videoView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            hudHostView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            hudHostView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            hudHostView.topAnchor.constraint(equalTo: contentView.topAnchor),
            hudHostView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor)
        ])
    }

    private func adaptWindowAspectRatioIfNeeded() {
        guard let win = window,
              !hudModel.isFullscreen,
              !hudModel.isPiPActive else {
            return
        }
        // Keep free edge/corner resizing and full-desktop Fill/Zoom unlocked; Metal handles letterbox/pillarbox framing.
        win.resizeIncrements = NSSize(width: 1, height: 1)

        guard let vTrack = session.metadata?.videoTracks.first(where: { $0.id == session.selectedVideoTrackID })
            ?? session.metadata?.videoTracks.first,
              vTrack.width > 0, vTrack.height > 0 else {
            return
        }

        let screenFrame = win.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let isNearFullDesktop = win.frame.width >= screenFrame.width - 40 && win.frame.height >= screenFrame.height - 40
        guard !hasUserResizedWindow, !win.isZoomed, !isNearFullDesktop else {
            return
        }

        let aspect = session.aspectRatioMode.fixedAspectRatio.map { CGFloat($0) }
            ?? (CGFloat(vTrack.width) / CGFloat(vTrack.height))
        let preferredMinWidth = min(960, screenFrame.width * 0.65)
        var targetWidth = min(max(preferredMinWidth, CGFloat(vTrack.width)), screenFrame.width * 0.85)
        var targetHeight = targetWidth / max(0.25, aspect)
        if targetHeight > screenFrame.height * 0.85 {
            targetHeight = screenFrame.height * 0.85
            targetWidth = targetHeight * aspect
        }
        targetWidth = max(win.minSize.width, min(targetWidth, screenFrame.width * 0.85))
        targetHeight = max(win.minSize.height, min(targetHeight, screenFrame.height * 0.85))

        var frame = win.frame
        let centerX = frame.midX
        let centerY = frame.midY
        frame.size = NSSize(width: targetWidth, height: targetHeight)
        var originX = centerX - targetWidth * 0.5
        var originY = centerY - targetHeight * 0.5
        originX = max(screenFrame.minX, min(originX, screenFrame.maxX - targetWidth))
        originY = max(screenFrame.minY, min(originY, screenFrame.maxY - targetHeight))
        frame.origin = NSPoint(x: originX, y: originY)
        win.setFrame(frame, display: true, animate: true)
    }

    func setAspectRatioMode(_ mode: VideoAspectRatioMode) {
        session.setAspectRatioMode(mode)
        applyAspectRatioChange(mode)
    }

    func cycleAspectRatioMode() {
        let next = session.cycleAspectRatioMode()
        applyAspectRatioChange(next)
    }

    private func applyAspectRatioChange(_ mode: VideoAspectRatioMode) {
        if let win = window, !hudModel.isFullscreen, !hudModel.isPiPActive {
            win.resizeIncrements = NSSize(width: 1, height: 1)
        }
        videoView.requestPausedRedraw()
        showToast("Screen Fit: \(mode.displayName)")
        revealHUDTemporarily()
    }

    func setScalingMode(_ mode: VideoScalingMode) {
        session.setScalingMode(mode)
        videoView.requestPausedRedraw()
        showToast("Sharpness: \(mode.shortName)")
        revealHUDTemporarily()
    }

    func togglePlayPauseAndReveal() {
        guard session.metadata != nil else { return }
        session.togglePlayPause()
        revealHUDTemporarily()
    }

    func seekRelativeAndReveal(_ delta: TimeInterval) {
        guard session.metadata != nil else { return }
        session.seekRelative(delta)
        revealHUDTemporarily()
    }

    func stepForwardFrameAndReveal() {
        guard session.metadata != nil else { return }
        session.stepForwardFrame()
        revealHUDTemporarily()
    }

    func stepBackwardFrameAndReveal() {
        guard session.metadata != nil else { return }
        session.stepBackwardFrame()
        revealHUDTemporarily()
    }

    func previousChapterAndReveal() {
        guard session.metadata != nil else { return }
        session.previousChapter()
        revealHUDTemporarily()
    }

    func nextChapterAndReveal() {
        guard session.metadata != nil else { return }
        session.nextChapter()
        revealHUDTemporarily()
    }

    func toggleABLoopWithToast() {
        guard session.metadata != nil else { return }
        session.toggleABLoop()
        if let a = session.loopStart, let b = session.loopEnd {
            showToast("Loop: \(Self.formatShortTime(a)) – \(Self.formatShortTime(b))")
        } else if let a = session.loopStart {
            showToast("Loop start set: \(Self.formatShortTime(a)) (press L for end)")
        } else {
            showToast("Loop turned off")
        }
        revealHUDTemporarily()
    }

    func clearABLoopWithToast() {
        guard session.metadata != nil else { return }
        session.clearABLoop()
        showToast("Loop turned off")
        revealHUDTemporarily()
    }

    func setPlaybackRateWithToast(_ rate: Double) {
        guard session.metadata != nil else { return }
        session.setRate(rate)
        let effective = session.playbackRate
        let formatted = effective == floor(effective) ? String(format: "%.0fx", effective) : String(format: "%.2gx", effective)
        showToast("Speed: \(formatted)")
        revealHUDTemporarily()
    }

    func adjustVolumeAndReveal(_ delta: Float) {
        if session.isMuted && delta > 0 {
            session.toggleMute()
        }
        session.setVolume(session.volume + delta)
        showToast("Volume: \(Int((session.volume * 100).rounded()))%")
        revealHUDTemporarily()
    }

    func toggleMuteAndReveal() {
        session.toggleMute()
        showToast(session.isMuted ? "Muted" : "Volume: \(Int((session.volume * 100).rounded()))%")
        revealHUDTemporarily()
    }

    func adjustSubtitleDelayWithToast(_ delta: TimeInterval) {
        session.adjustSubtitleDelay(delta)
        showToast(String(format: "Subtitle Sync: %+.1fs", session.subtitleDelay))
        revealHUDTemporarily()
    }

    func resetSubtitleDelayWithToast() {
        session.resetSubtitleDelay()
        showToast("Subtitle Sync: 0.0s")
        revealHUDTemporarily()
    }

    func adjustAudioDelayWithToast(_ delta: TimeInterval) {
        session.adjustAudioDelay(delta)
        showToast(String(format: "Sound Sync: %+.0f ms", session.audioDelay * 1000))
        revealHUDTemporarily()
    }

    func resetAudioDelayWithToast() {
        session.resetAudioDelay()
        showToast("Sound Sync: 0 ms")
        revealHUDTemporarily()
    }

    func togglePlaylistDrawer() {
        guard session.metadata != nil else { return }
        hudModel.isPlaylistVisible.toggle()
        revealHUDTemporarily()
    }

    func toggleStatsOverlay() {
        hudModel.showStatsOverlay.toggle()
        revealHUDTemporarily()
    }

    func presentAISubtitleGenerator() {
        guard session.metadata != nil else { return }
        hudModel.showAISubtitleSheet = true
        revealHUDTemporarily()
    }

    func toggleFullscreen() {
        if hudModel.isPiPActive {
            togglePictureInPicture()
        }
        window?.toggleFullScreen(nil)
    }

    private func showToast(_ message: String) {
        hudModel.showToast(message)
    }

    private func revealHUDTemporarily() {
        hideHUDWorkItem?.cancel()
        if !hudModel.isHUDVisible {
            hudModel.isHUDVisible = true
        }
        if !hudModel.isPiPActive {
            setWindowButtonsHidden(false)
        }

        guard session.state == .playing,
              !hudModel.isPlaylistVisible,
              !hudModel.showAISubtitleSheet,
              !hudModel.showSubtitleSearch,
              !hudModel.showExportSheet,
              !hudModel.showWatchPartyPopover,
              hudModel.activePopoverCount == 0,
              !hudModel.isScrubbingTimeline else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.session.state == .playing,
                  !self.hudModel.isPlaylistVisible,
                  !self.hudModel.showAISubtitleSheet,
                  !self.hudModel.showSubtitleSearch,
                  !self.hudModel.showExportSheet,
                  !self.hudModel.showWatchPartyPopover,
                  self.hudModel.activePopoverCount == 0,
                  !self.hudModel.isScrubbingTimeline else { return }
            self.hudModel.isHUDVisible = false
            self.setWindowButtonsHidden(true)
            NSCursor.setHiddenUntilMouseMoves(true)
        }
        hideHUDWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2, execute: work)
    }

    private func setWindowButtonsHidden(_ hidden: Bool) {
        guard areWindowButtonsHidden != hidden, let win = window else { return }
        areWindowButtonsHidden = hidden
        let alpha: CGFloat = hidden ? 0.0 : 1.0
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            win.standardWindowButton(type)?.animator().alphaValue = alpha
        }
    }

    private func installMouseTracking() {
        guard let contentView = window?.contentView else { return }
        let area = NSTrackingArea(
            rect: contentView.bounds,
            options: [.activeInActiveApp, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        contentView.addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        revealHUDTemporarily()
    }

    override func mouseDown(with event: NSEvent) {
        revealHUDTemporarily()
        if event.modifierFlags.contains(.option),
           videoView.handleSubtitleWordLookup(atWindowPoint: event.locationInWindow) {
            return
        }
        if event.clickCount == 2, session.metadata != nil {
            if hudModel.isPiPActive {
                togglePictureInPicture()
            } else {
                toggleFullscreen()
            }
        } else {
            super.mouseDown(with: event)
        }
    }

    func toggleColorScopes() {
        guard session.metadata != nil else { return }
        hudModel.showColorScopes.toggle()
        videoView.requestPausedRedraw()
        revealHUDTemporarily()
    }

    func toggleSubtitleSearch() {
        guard session.metadata != nil, !hudModel.isPiPActive else { return }
        hudModel.showSubtitleSearch.toggle()
        revealHUDTemporarily()
    }

    func presentExportSelectionSheet() {
        guard session.metadata != nil, !hudModel.isPiPActive else { return }
        hudModel.showExportSheet = true
        revealHUDTemporarily()
    }

    func toggleWatchPartyPopover() {
        guard session.metadata != nil, !hudModel.isPiPActive else { return }
        hudModel.showWatchPartyPopover.toggle()
        revealHUDTemporarily()
    }

    func openSecondaryExternalSubtitlePanel() {
        guard session.metadata != nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.title = "Choose a Second Subtitle File"
        panel.allowedContentTypes = [
            UTType(filenameExtension: "srt"),
            UTType(filenameExtension: "vtt"),
            UTType(filenameExtension: "ass"),
            UTType(filenameExtension: "ssa")
        ].compactMap { $0 }

        let applySelectedURL: (URL) -> Void = { [weak self] url in
            guard let self else { return }
            do {
                try self.session.loadSecondaryExternalSubtitle(url: url)
                self.showToast("Second subtitle: \(url.lastPathComponent)")
            } catch {
                self.showToast("Couldn't open second subtitle: \(error.localizedDescription)")
            }
            self.revealHUDTemporarily()
        }

        if let win = window {
            panel.beginSheetModal(for: win) { response in
                if response == .OK, let url = panel.url {
                    applySelectedURL(url)
                }
            }
        } else if panel.runModal() == .OK, let url = panel.url {
            applySelectedURL(url)
        }
    }

    private func installKeyboardMonitor() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            return self.handleKeyDown(event) ? nil : event
        }
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let char = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if hudModel.showWatchPartyPopover {
            let mods = flags.intersection([.command, .option, .control, .shift])
            if event.keyCode == 53 || (mods == [.command, .shift] && char == "w") {
                hudModel.showWatchPartyPopover = false
                return true
            }
            return false
        }
        if hudModel.showExportSheet {
            if event.keyCode == 53 {
                if session.clipExportProgress != nil {
                    session.cancelABClipExport()
                }
                hudModel.showExportSheet = false
                return true
            }
            return false
        }
        if hudModel.showAISubtitleSheet {
            if event.keyCode == 53 {
                hudModel.showAISubtitleSheet = false
                return true
            }
            return false
        }
        if hudModel.showSubtitleSearch {
            if event.keyCode == 53 {
                hudModel.showSubtitleSearch = false
                return true
            }
            // Allow ⌘F to toggle search closed even while search text field has focus
            let mods = flags.intersection([.command, .option, .control, .shift])
            if mods == [.command] && char == "f" {
                hudModel.showSubtitleSearch = false
                return true
            }
            return false
        }
        if window?.attachedSheet != nil || hudModel.activePopoverCount > 0 || window?.firstResponder is NSTextView {
            return false
        }

        let mods = flags.intersection([.command, .option, .control, .shift])

        if mods.contains(.command) {
            if mods == [.command] && char == "o" {
                presentOpenPanel(appendToPlaylist: false)
                return true
            }
            if mods == [.command] && char == "s" {
                captureScreenshotWithToast()
                return true
            }
            if mods == [.command] && char == "f" {
                toggleSubtitleSearch()
                return true
            }
            if mods == [.command, .shift] && char == "e" {
                presentExportSelectionSheet()
                return true
            }
            if mods == [.command, .shift] && char == "w" {
                toggleWatchPartyPopover()
                return true
            }
            if mods == [.command, .option] && char == "p" {
                togglePictureInPicture()
                return true
            }
            if mods.subtracting([.shift]) == [.command] && char == "/" {
                onShowKeyboardShortcuts?()
                return true
            }
            return false
        }

        if mods == [.option] && char == "i" {
            toggleColorScopes()
            return true
        }

        guard mods.intersection([.option, .control]).isEmpty || ((event.keyCode == 123 || event.keyCode == 124) && mods == [.option]) else {
            return false
        }

        if event.characters == "?" {
            onShowKeyboardShortcuts?()
            return true
        }

        let hasMedia = session.metadata != nil

        switch event.keyCode {
        case 49: // Space
            guard hasMedia else { return false }
            togglePlayPauseAndReveal()
            return true

        case 123: // Left arrow
            guard hasMedia else { return false }
            if mods == [.option] {
                previousChapterAndReveal()
            } else if mods == [.shift] {
                seekRelativeAndReveal(-1.0)
            } else if mods.isEmpty {
                seekRelativeAndReveal(-5.0)
            } else {
                return false
            }
            return true

        case 124: // Right arrow
            guard hasMedia else { return false }
            if mods == [.option] {
                nextChapterAndReveal()
            } else if mods == [.shift] {
                seekRelativeAndReveal(1.0)
            } else if mods.isEmpty {
                seekRelativeAndReveal(5.0)
            } else {
                return false
            }
            return true

        case 126: // Up arrow
            guard hasMedia, mods.isEmpty else { return false }
            adjustVolumeAndReveal(0.05)
            return true

        case 125: // Down arrow
            guard hasMedia, mods.isEmpty else { return false }
            adjustVolumeAndReveal(-0.05)
            return true

        case 51: // Backspace
            guard hasMedia, mods.isEmpty else { return false }
            setPlaybackRateWithToast(1.0)
            return true

        default:
            break
        }

        switch char {
        case "f":
            toggleFullscreen()
            return true
        case "o":
            presentOpenPanel(appendToPlaylist: false)
            return true
        case "m":
            guard hasMedia else { return false }
            toggleMuteAndReveal()
            return true
        case "i":
            guard hasMedia else { return false }
            toggleStatsOverlay()
            return true
        case "p":
            guard hasMedia else { return false }
            togglePlaylistDrawer()
            return true
        case ".":
            guard hasMedia else { return false }
            stepForwardFrameAndReveal()
            return true
        case ",":
            guard hasMedia else { return false }
            stepBackwardFrameAndReveal()
            return true
        case "l":
            guard hasMedia else { return false }
            toggleABLoopWithToast()
            return true
        case "[":
            guard hasMedia else { return false }
            setPlaybackRateWithToast(session.playbackRate - 0.25)
            return true
        case "]":
            guard hasMedia else { return false }
            setPlaybackRateWithToast(session.playbackRate + 0.25)
            return true
        case "a":
            guard hasMedia else { return false }
            cycleAudioTrack()
            return true
        case "s":
            guard hasMedia else { return false }
            cycleSubtitleTrack()
            return true
        case "k":
            if hasMedia, session.skipIntroTarget != nil {
                session.skipActiveIntro()
                return true
            }
            return false
        case "r":
            if hasMedia {
                cycleAspectRatioMode()
                return true
            }
            return false
        case "g":
            guard hasMedia else { return false }
            adjustSubtitleDelayWithToast(-0.1)
            return true
        case "h":
            guard hasMedia else { return false }
            adjustSubtitleDelayWithToast(0.1)
            return true
        case "b":
            guard hasMedia else { return false }
            adjustAudioDelayWithToast(-0.05)
            return true
        case "n":
            guard hasMedia else { return false }
            adjustAudioDelayWithToast(0.05)
            return true
        default:
            return false
        }
    }

    func cycleAudioTrack() {
        guard let tracks = session.metadata?.audioTracks, tracks.count > 1,
              let idx = tracks.firstIndex(where: { $0.id == session.selectedAudioTrackID }) else { return }
        let next = tracks[(idx + 1) % tracks.count]
        session.selectAudioTrack(id: next.id)
        showToast("Audio: \(next.displayName)")
        revealHUDTemporarily()
    }

    func cycleSubtitleTrack() {
        enum SubChoice {
            case embedded(MediaTrackInfo)
            case external(ExternalSubtitleOption)
        }
        let embedded = session.metadata?.subtitleTracks ?? []
        let external = session.externalSubtitleTracks
        let choices: [SubChoice] = embedded.map(SubChoice.embedded) + external.map(SubChoice.external)
        guard !choices.isEmpty else { return }

        let currentChoiceIdx: Int?
        if session.selectedSubtitleTrackID >= 0 {
            currentChoiceIdx = choices.firstIndex {
                if case .embedded(let t) = $0 { return t.id == session.selectedSubtitleTrackID }
                return false
            }
        } else if let extURL = session.externalSubtitleURL?.standardizedFileURL {
            currentChoiceIdx = choices.firstIndex {
                if case .external(let e) = $0 { return e.url.standardizedFileURL == extURL }
                return false
            }
        } else {
            currentChoiceIdx = nil
        }

        let nextIdx = currentChoiceIdx.map { $0 + 1 } ?? 0
        if nextIdx < choices.count {
            switch choices[nextIdx] {
            case .embedded(let track):
                session.selectSubtitleTrack(id: track.id)
                showToast("Subtitles: \(track.displayName)")
            case .external(let option):
                do {
                    try session.loadExternalSubtitle(url: option.url)
                    showToast("Subtitles: \(option.displayName)")
                } catch {
                    showToast("Couldn't open subtitle: \(error.localizedDescription)")
                }
            }
        } else {
            session.selectSubtitleTrack(id: -1)
            showToast("Subtitles: Off")
        }
        revealHUDTemporarily()
    }

    private static func formatShortTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }

    // MARK: - NSWindowDelegate

    func windowDidEndLiveResize(_ notification: Notification) {
        guard !hudModel.isFullscreen, !hudModel.isPiPActive else { return }
        hasUserResizedWindow = true
    }

    func windowShouldZoom(_ window: NSWindow, toFrame newFrame: NSRect) -> Bool {
        if !hudModel.isFullscreen && !hudModel.isPiPActive {
            hasUserResizedWindow = true
        }
        return true
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        hudModel.isFullscreen = true
        revealHUDTemporarily()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        hudModel.isFullscreen = false
        if pendingPiPAfterFullscreenExit {
            pendingPiPAfterFullscreenExit = false
            togglePictureInPicture()
        } else {
            revealHUDTemporarily()
        }
    }

    func windowWillClose(_ notification: Notification) {
        openRequestCounter &+= 1
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        hideHUDWorkItem?.cancel()
        hudModel.cancelToast()
        videoView.teardownDisplayLink()
        session.close()
        session.flushHistory()
        window?.representedURL = nil
        window?.title = "Luma"
    }
}
