import AppKit
import LumaCore

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSMenuItemValidation {
    private var windowController: PlayerWindowController?
    private var pendingOpenURLs: [URL] = []
    private var hasFinishedLaunching = false
    private lazy var shortcutsController = KeyboardShortcutsWindowController()

    private var openRecentMenu: NSMenu?
    private var speedMenu: NSMenu?
    private var aspectRatioMenu: NSMenu?
    private var upscalingMenu: NSMenu?
    private var audioTrackMenu: NSMenu?
    private var subtitleTrackMenu: NSMenu?
    private var subtitleFontMenu: NSMenu?
    private var subtitleBackdropMenu: NSMenu?
    private var subtitleSizeMenu: NSMenu?

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        withExtendedLifetime(delegate) {
            app.delegate = delegate
            app.setActivationPolicy(.regular)
            app.run()
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()

        let controller = PlayerWindowController()
        controller.onShowKeyboardShortcuts = { [weak self] in
            self?.showKeyboardShortcutsMenuAction(nil)
        }
        self.windowController = controller
        self.hasFinishedLaunching = true
        presentPlayerWindow(controller)

        if !pendingOpenURLs.isEmpty {
            let urls = pendingOpenURLs
            pendingOpenURLs.removeAll()
            controller.openMedia(urls: urls)
        } else {
            let cliURLs = Self.extractLaunchFileURLs(from: CommandLine.arguments)
            if !cliURLs.isEmpty {
                controller.openMedia(urls: cliURLs)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard !urls.isEmpty else { return }
        // LaunchServices often delivers openURLs between willFinishLaunching and didFinishLaunching.
        guard hasFinishedLaunching, let controller = windowController else {
            pendingOpenURLs.append(contentsOf: urls)
            return
        }
        presentPlayerWindow(controller)
        controller.openMedia(urls: urls)
    }

    private func presentPlayerWindow(_ controller: PlayerWindowController) {
        if let window = controller.window, window.isMiniaturized {
            window.deminiaturize(nil)
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        NSApp.unhide(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func extractLaunchFileURLs(from arguments: [String]) -> [URL] {
        arguments.dropFirst().compactMap { arg -> URL? in
            guard !arg.hasPrefix("-") else { return nil }
            let url = URL(fileURLWithPath: arg)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                return nil
            }
            return url
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let controller = windowController {
            presentPlayerWindow(controller)
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.session.close()
        windowController?.session.flushHistory()
    }

    // MARK: - File Actions

    @objc private func openFileMenuAction(_ sender: Any?) {
        windowController?.presentOpenPanel()
    }

    @objc private func addToPlaylistMenuAction(_ sender: Any?) {
        windowController?.presentOpenPanel(appendToPlaylist: true)
    }

    @objc private func openRecentItemAction(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        windowController?.openMedia(url: url, restoreHistory: true)
    }

    @objc private func clearRecentMenuAction(_ sender: Any?) {
        windowController?.session.clearRecentFiles()
    }

    @objc private func openSubtitleMenuAction(_ sender: Any?) {
        windowController?.presentSubtitleOpenPanel()
    }

    @objc private func captureScreenshotMenuAction(_ sender: Any?) {
        windowController?.captureScreenshotWithToast()
    }

    // MARK: - Playback Actions

    @objc private func togglePlayPauseMenuAction(_ sender: Any?) {
        windowController?.togglePlayPauseAndReveal()
    }

    @objc private func skipForwardMenuAction(_ sender: Any?) {
        windowController?.seekRelativeAndReveal(5.0)
    }

    @objc private func skipBackwardMenuAction(_ sender: Any?) {
        windowController?.seekRelativeAndReveal(-5.0)
    }

    @objc private func fineSeekForwardMenuAction(_ sender: Any?) {
        windowController?.seekRelativeAndReveal(1.0)
    }

    @objc private func fineSeekBackwardMenuAction(_ sender: Any?) {
        windowController?.seekRelativeAndReveal(-1.0)
    }

    @objc private func stepForwardFrameMenuAction(_ sender: Any?) {
        windowController?.stepForwardFrameAndReveal()
    }

    @objc private func stepBackwardFrameMenuAction(_ sender: Any?) {
        windowController?.stepBackwardFrameAndReveal()
    }

    @objc private func nextChapterMenuAction(_ sender: Any?) {
        windowController?.nextChapterAndReveal()
    }

    @objc private func previousChapterMenuAction(_ sender: Any?) {
        windowController?.previousChapterAndReveal()
    }

    @objc private func nextTrackMenuAction(_ sender: Any?) {
        windowController?.playNextInPlaylist()
    }

    @objc private func previousTrackMenuAction(_ sender: Any?) {
        windowController?.playPreviousInPlaylist()
    }

    @objc private func increaseSpeedMenuAction(_ sender: Any?) {
        guard let session = windowController?.session else { return }
        windowController?.setPlaybackRateWithToast(session.playbackRate + 0.25)
    }

    @objc private func decreaseSpeedMenuAction(_ sender: Any?) {
        guard let session = windowController?.session else { return }
        windowController?.setPlaybackRateWithToast(session.playbackRate - 0.25)
    }

    @objc private func resetSpeedMenuAction(_ sender: Any?) {
        windowController?.setPlaybackRateWithToast(1.0)
    }

    @objc private func selectSpeedPresetMenuAction(_ sender: NSMenuItem) {
        guard let rate = sender.representedObject as? Double else { return }
        windowController?.setPlaybackRateWithToast(rate)
    }

    @objc private func toggleABLoopMenuAction(_ sender: Any?) {
        windowController?.toggleABLoopWithToast()
    }

    @objc private func clearABLoopMenuAction(_ sender: Any?) {
        windowController?.clearABLoopWithToast()
    }

    // MARK: - Video & Window Actions

    @objc private func toggleFullscreenMenuAction(_ sender: Any?) {
        windowController?.toggleFullscreen()
    }

    @objc private func togglePiPMenuAction(_ sender: Any?) {
        windowController?.togglePictureInPicture()
    }

    @objc private func toggleStatsMenuAction(_ sender: Any?) {
        windowController?.toggleStatsOverlay()
    }

    @objc private func togglePlaylistMenuAction(_ sender: Any?) {
        windowController?.togglePlaylistDrawer()
    }

    @objc private func cycleAspectRatioMenuAction(_ sender: Any?) {
        windowController?.cycleAspectRatioMode()
    }

    @objc private func selectAspectRatioMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let mode = VideoAspectRatioMode(rawValue: raw) else { return }
        windowController?.setAspectRatioMode(mode)
    }

    @objc private func selectScalingModeMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int32,
              let mode = VideoScalingMode(rawValue: raw) else { return }
        windowController?.setScalingMode(mode)
    }

    // MARK: - Audio & Subtitle Actions

    @objc private func cycleAudioTrackMenuAction(_ sender: Any?) {
        windowController?.cycleAudioTrack()
    }

    @objc private func selectAudioTrackMenuAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int32 else { return }
        windowController?.session.selectAudioTrack(id: id)
    }

    @objc private func volumeUpMenuAction(_ sender: Any?) {
        windowController?.adjustVolumeAndReveal(0.05)
    }

    @objc private func volumeDownMenuAction(_ sender: Any?) {
        windowController?.adjustVolumeAndReveal(-0.05)
    }

    @objc private func toggleMuteMenuAction(_ sender: Any?) {
        windowController?.toggleMuteAndReveal()
    }

    @objc private func audioDelayEarlierMenuAction(_ sender: Any?) {
        windowController?.adjustAudioDelayWithToast(-0.05)
    }

    @objc private func audioDelayLaterMenuAction(_ sender: Any?) {
        windowController?.adjustAudioDelayWithToast(0.05)
    }

    @objc private func resetAudioDelayMenuAction(_ sender: Any?) {
        windowController?.resetAudioDelayWithToast()
    }

    @objc private func cycleSubtitleTrackMenuAction(_ sender: Any?) {
        windowController?.cycleSubtitleTrack()
    }

    @objc private func skipIntroMenuAction(_ sender: Any?) {
        windowController?.session.skipActiveIntro()
    }

    @objc private func selectSubtitleTrackMenuAction(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? Int32 else { return }
        windowController?.session.selectSubtitleTrack(id: id)
    }

    @objc private func selectExternalSubtitleMenuAction(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        try? windowController?.session.loadExternalSubtitle(url: url)
    }

    @objc private func openAISubtitleMenuAction(_ sender: Any?) {
        windowController?.presentAISubtitleGenerator()
    }

    @objc private func openSecondarySubtitleMenuAction(_ sender: Any?) {
        windowController?.openSecondaryExternalSubtitlePanel()
    }

    @objc private func toggleSubtitleSearchMenuAction(_ sender: Any?) {
        windowController?.toggleSubtitleSearch()
    }

    @objc private func exportSelectionMenuAction(_ sender: Any?) {
        windowController?.presentExportSelectionSheet()
    }

    @objc private func toggleColorScopesMenuAction(_ sender: Any?) {
        windowController?.toggleColorScopes()
    }

    @objc private func toggleWatchPartyMenuAction(_ sender: Any?) {
        windowController?.toggleWatchPartyPopover()
    }

    @objc private func toggleSkipSilencesMenuAction(_ sender: Any?) {
        guard let session = windowController?.session else { return }
        session.setSkipSilenceEnabled(!session.skipSilenceEnabled)
    }

    @objc private func toggleWaveformMenuAction(_ sender: Any?) {
        windowController?.hudModel.showWaveform.toggle()
    }

    @objc private func toggleSpatialAudioMenuAction(_ sender: Any?) {
        guard let session = windowController?.session else { return }
        var state = session.audioMixerState
        state.channelMode = (state.channelMode == .spatialMultichannel) ? .stereoMix : .spatialMultichannel
        session.updateAudioMixerState(state)
    }

    @objc private func subtitleDelayEarlierMenuAction(_ sender: Any?) {
        windowController?.adjustSubtitleDelayWithToast(-0.1)
    }

    @objc private func subtitleDelayLaterMenuAction(_ sender: Any?) {
        windowController?.adjustSubtitleDelayWithToast(0.1)
    }

    @objc private func resetSubtitleDelayMenuAction(_ sender: Any?) {
        windowController?.resetSubtitleDelayWithToast()
    }

    @objc private func selectSubtitleFontMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = SubtitleFontStyle(rawValue: raw) else { return }
        windowController?.session.setSubtitleFontStyle(style)
    }

    @objc private func selectSubtitleBackdropMenuAction(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
              let style = SubtitleBackgroundStyle(rawValue: raw) else { return }
        windowController?.session.setSubtitleBackgroundStyle(style)
    }

    @objc private func selectSubtitleSizeMenuAction(_ sender: NSMenuItem) {
        guard let scale = sender.representedObject as? Float else { return }
        windowController?.session.setSubtitleScale(scale)
    }

    @objc private func showKeyboardShortcutsMenuAction(_ sender: Any?) {
        shortcutsController.present(relativeTo: windowController?.window)
    }

    // MARK: - Main Menu Construction

    private func makeMenuItem(
        title: String,
        action: Selector,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = [],
        representedObject: Any? = nil
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        item.keyEquivalentModifierMask = modifiers
        item.representedObject = representedObject
        return item
    }

    private func specialKeyString(_ code: Int) -> String {
        UnicodeScalar(code).map { String($0) } ?? ""
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let leftKey = specialKeyString(NSLeftArrowFunctionKey)
        let rightKey = specialKeyString(NSRightArrowFunctionKey)
        let upKey = specialKeyString(NSUpArrowFunctionKey)
        let downKey = specialKeyString(NSDownArrowFunctionKey)
        let backspaceKey = specialKeyString(NSBackspaceCharacter)

        // Luma App Menu
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About Luma", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(makeMenuItem(title: "Keyboard Shortcuts…", action: #selector(showKeyboardShortcutsMenuAction(_:)), key: "/", modifiers: [.command]))
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit Luma", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        // File Menu
        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(makeMenuItem(title: "Open File…", action: #selector(openFileMenuAction(_:)), key: "o", modifiers: [.command]))
        fileMenu.addItem(makeMenuItem(title: "Add to Playlist…", action: #selector(addToPlaylistMenuAction(_:))))
        fileMenu.addItem(makeSubmenuItem(title: "Open Recent", assignTo: &openRecentMenu))
        fileMenu.addItem(.separator())
        fileMenu.addItem(makeMenuItem(title: "Add Subtitle File…", action: #selector(openSubtitleMenuAction(_:))))
        fileMenu.addItem(makeMenuItem(title: "Add Second Subtitle…", action: #selector(openSecondarySubtitleMenuAction(_:))))
        fileMenu.addItem(.separator())
        fileMenu.addItem(makeMenuItem(title: "Save Screenshot", action: #selector(captureScreenshotMenuAction(_:)), key: "s", modifiers: [.command]))
        fileMenu.addItem(makeMenuItem(title: "Export Clip or GIF…", action: #selector(exportSelectionMenuAction(_:)), key: "e", modifiers: [.command, .shift]))
        fileMenuItem.submenu = fileMenu

        // Playback Menu
        let playbackMenuItem = NSMenuItem()
        mainMenu.addItem(playbackMenuItem)
        let playbackMenu = NSMenu(title: "Playback")
        playbackMenu.delegate = self
        playbackMenu.addItem(makeMenuItem(title: "Play / Pause", action: #selector(togglePlayPauseMenuAction(_:)), key: " "))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(makeMenuItem(title: "Skip Forward 5s", action: #selector(skipForwardMenuAction(_:)), key: rightKey))
        playbackMenu.addItem(makeMenuItem(title: "Skip Backward 5s", action: #selector(skipBackwardMenuAction(_:)), key: leftKey))
        playbackMenu.addItem(makeMenuItem(title: "Nudge Forward 1s", action: #selector(fineSeekForwardMenuAction(_:)), key: rightKey, modifiers: [.shift]))
        playbackMenu.addItem(makeMenuItem(title: "Nudge Backward 1s", action: #selector(fineSeekBackwardMenuAction(_:)), key: leftKey, modifiers: [.shift]))
        playbackMenu.addItem(makeMenuItem(title: "Next Frame", action: #selector(stepForwardFrameMenuAction(_:)), key: "."))
        playbackMenu.addItem(makeMenuItem(title: "Previous Frame", action: #selector(stepBackwardFrameMenuAction(_:)), key: ","))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(makeMenuItem(title: "Next Chapter", action: #selector(nextChapterMenuAction(_:)), key: rightKey, modifiers: [.option]))
        playbackMenu.addItem(makeMenuItem(title: "Previous Chapter", action: #selector(previousChapterMenuAction(_:)), key: leftKey, modifiers: [.option]))
        playbackMenu.addItem(makeMenuItem(title: "Skip Intro / Credits", action: #selector(skipIntroMenuAction(_:)), key: "k"))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(makeMenuItem(title: "Next in Playlist", action: #selector(nextTrackMenuAction(_:))))
        playbackMenu.addItem(makeMenuItem(title: "Previous in Playlist", action: #selector(previousTrackMenuAction(_:))))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(makeSubmenuItem(title: "Playback Speed", assignTo: &speedMenu))
        playbackMenu.addItem(makeMenuItem(title: "Slower (-0.25x)", action: #selector(decreaseSpeedMenuAction(_:)), key: "["))
        playbackMenu.addItem(makeMenuItem(title: "Faster (+0.25x)", action: #selector(increaseSpeedMenuAction(_:)), key: "]"))
        playbackMenu.addItem(makeMenuItem(title: "Normal Speed (1x)", action: #selector(resetSpeedMenuAction(_:)), key: backspaceKey))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(makeMenuItem(title: "Loop Section", action: #selector(toggleABLoopMenuAction(_:)), key: "l"))
        playbackMenu.addItem(makeMenuItem(title: "Turn Off Loop", action: #selector(clearABLoopMenuAction(_:))))
        playbackMenu.addItem(.separator())
        playbackMenu.addItem(makeMenuItem(title: "Watch Together…", action: #selector(toggleWatchPartyMenuAction(_:)), key: "w", modifiers: [.command, .shift]))
        playbackMenuItem.submenu = playbackMenu

        // Video Menu
        let videoMenuItem = NSMenuItem()
        mainMenu.addItem(videoMenuItem)
        let videoMenu = NSMenu(title: "Video")
        videoMenu.addItem(makeMenuItem(title: "Enter Fullscreen", action: #selector(toggleFullscreenMenuAction(_:)), key: "f"))
        videoMenu.addItem(makeMenuItem(title: "Picture in Picture", action: #selector(togglePiPMenuAction(_:)), key: "p", modifiers: [.command, .option]))
        videoMenu.addItem(makeMenuItem(title: "Video & Sound Info", action: #selector(toggleStatsMenuAction(_:)), key: "i"))
        videoMenu.addItem(makeMenuItem(title: "Color & Brightness Graphs", action: #selector(toggleColorScopesMenuAction(_:)), key: "i", modifiers: [.option]))
        videoMenu.addItem(makeMenuItem(title: "Show Playlist", action: #selector(togglePlaylistMenuAction(_:)), key: "p"))
        videoMenu.addItem(.separator())
        videoMenu.addItem(makeMenuItem(title: "Next Screen Fit", action: #selector(cycleAspectRatioMenuAction(_:)), key: "r"))
        videoMenu.addItem(makeSubmenuItem(title: "Screen Fit", assignTo: &aspectRatioMenu))
        videoMenu.addItem(makeSubmenuItem(title: "Picture Sharpness", assignTo: &upscalingMenu))
        videoMenuItem.submenu = videoMenu

        // Audio Menu
        let audioMenuItem = NSMenuItem()
        mainMenu.addItem(audioMenuItem)
        let audioMenu = NSMenu(title: "Audio")
        audioMenu.addItem(makeMenuItem(title: "Next Audio Track", action: #selector(cycleAudioTrackMenuAction(_:)), key: "a"))
        audioMenu.addItem(makeSubmenuItem(title: "Audio Track", assignTo: &audioTrackMenu))
        audioMenu.addItem(.separator())
        audioMenu.addItem(makeMenuItem(title: "Volume Up", action: #selector(volumeUpMenuAction(_:)), key: upKey))
        audioMenu.addItem(makeMenuItem(title: "Volume Down", action: #selector(volumeDownMenuAction(_:)), key: downKey))
        audioMenu.addItem(makeMenuItem(title: "Mute / Unmute", action: #selector(toggleMuteMenuAction(_:)), key: "m"))
        audioMenu.addItem(.separator())
        audioMenu.addItem(makeMenuItem(title: "Sound Earlier (-50 ms)", action: #selector(audioDelayEarlierMenuAction(_:)), key: "b"))
        audioMenu.addItem(makeMenuItem(title: "Sound Later (+50 ms)", action: #selector(audioDelayLaterMenuAction(_:)), key: "n"))
        audioMenu.addItem(makeMenuItem(title: "Reset Sound Sync", action: #selector(resetAudioDelayMenuAction(_:))))
        audioMenu.addItem(.separator())
        audioMenu.addItem(makeMenuItem(title: "Surround Sound (5.1 / 7.1)", action: #selector(toggleSpatialAudioMenuAction(_:))))
        audioMenu.addItem(makeMenuItem(title: "Speed Up Silent Parts", action: #selector(toggleSkipSilencesMenuAction(_:))))
        audioMenu.addItem(makeMenuItem(title: "Show Sound Wave on Timeline", action: #selector(toggleWaveformMenuAction(_:))))
        audioMenuItem.submenu = audioMenu

        // Subtitles Menu
        let subtitlesMenuItem = NSMenuItem()
        mainMenu.addItem(subtitlesMenuItem)
        let subtitlesMenu = NSMenu(title: "Subtitles")
        subtitlesMenu.addItem(makeMenuItem(title: "Next Subtitle Track", action: #selector(cycleSubtitleTrackMenuAction(_:)), key: "s"))
        subtitlesMenu.addItem(makeSubmenuItem(title: "Subtitle Track", assignTo: &subtitleTrackMenu))
        subtitlesMenu.addItem(makeMenuItem(title: "Add Subtitle File…", action: #selector(openSubtitleMenuAction(_:))))
        subtitlesMenu.addItem(makeMenuItem(title: "Add Second Subtitle…", action: #selector(openSecondarySubtitleMenuAction(_:))))
        subtitlesMenu.addItem(makeMenuItem(title: "Search Words & Chapters…", action: #selector(toggleSubtitleSearchMenuAction(_:)), key: "f", modifiers: [.command]))
        subtitlesMenu.addItem(makeMenuItem(title: "Create or Translate Subtitles…", action: #selector(openAISubtitleMenuAction(_:))))
        subtitlesMenu.addItem(.separator())
        subtitlesMenu.addItem(makeMenuItem(title: "Subtitles Earlier (-0.1s)", action: #selector(subtitleDelayEarlierMenuAction(_:)), key: "g"))
        subtitlesMenu.addItem(makeMenuItem(title: "Subtitles Later (+0.1s)", action: #selector(subtitleDelayLaterMenuAction(_:)), key: "h"))
        subtitlesMenu.addItem(makeMenuItem(title: "Reset Subtitle Sync", action: #selector(resetSubtitleDelayMenuAction(_:))))
        subtitlesMenu.addItem(.separator())
        subtitlesMenu.addItem(makeSubmenuItem(title: "Font", assignTo: &subtitleFontMenu))
        subtitlesMenu.addItem(makeSubmenuItem(title: "Background", assignTo: &subtitleBackdropMenu))
        subtitlesMenu.addItem(makeSubmenuItem(title: "Text Size", assignTo: &subtitleSizeMenu))
        subtitlesMenuItem.submenu = subtitlesMenu

        // Window Menu
        let windowMenuItem = NSMenuItem()
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom", action: #selector(NSWindow.performZoom(_:)), keyEquivalent: "")
        windowMenuItem.submenu = windowMenu

        // Help Menu
        let helpMenuItem = NSMenuItem()
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenu.addItem(makeMenuItem(title: "Keyboard Shortcuts…", action: #selector(showKeyboardShortcutsMenuAction(_:)), key: "/", modifiers: [.command]))
        helpMenuItem.submenu = helpMenu

        NSApp.mainMenu = mainMenu
    }

    private func makeSubmenuItem(title: String, assignTo slot: inout NSMenu?) -> NSMenuItem {
        let menuItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.delegate = self
        menuItem.submenu = submenu
        slot = submenu
        return menuItem
    }

    // MARK: - NSMenuItemValidation

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        // Prevent playback/navigation menu shortcuts without ⌘ (including ⇧←/→, ⌥←/→, ⌥I, bare keys)
        // from hijacking text editing inside search, sheets, popovers, or open panels.
        let mods = menuItem.keyEquivalentModifierMask
        if !menuItem.keyEquivalent.isEmpty && !mods.contains(.command) {
            let hud = windowController?.hudModel
            if NSApp.keyWindow !== windowController?.window ||
               windowController?.window?.attachedSheet != nil ||
               (hud?.showAISubtitleSheet ?? false) ||
               (hud?.showSubtitleSearch ?? false) ||
               (hud?.showExportSheet ?? false) ||
               (hud?.showWatchPartyPopover ?? false) ||
               (hud?.activePopoverCount ?? 0) > 0 ||
               NSApp.keyWindow?.firstResponder is NSTextView {
                return false
            }
        }

        let hasMedia = windowController?.session.metadata != nil
        switch menuItem.action {
        case #selector(togglePlayPauseMenuAction(_:)):
            menuItem.title = (windowController?.session.state == .playing) ? "Pause" : "Play"
            return hasMedia
        case #selector(toggleFullscreenMenuAction(_:)):
            menuItem.title = (windowController?.hudModel.isFullscreen ?? false) ? "Exit Fullscreen" : "Enter Fullscreen"
            return true
        case #selector(toggleMuteMenuAction(_:)):
            menuItem.title = (windowController?.session.isMuted ?? false) ? "Unmute" : "Mute"
            return hasMedia
        case #selector(toggleABLoopMenuAction(_:)):
            if let s = windowController?.session {
                if s.loopStart == nil {
                    menuItem.title = "Mark Loop Start"
                } else if s.loopEnd == nil {
                    menuItem.title = "Mark Loop End"
                } else {
                    menuItem.title = "Turn Off Loop"
                }
            }
            return hasMedia
        case #selector(clearABLoopMenuAction(_:)):
            return hasMedia && (windowController?.session.loopStart != nil)
        case #selector(toggleSpatialAudioMenuAction(_:)):
            menuItem.state = (windowController?.session.audioMixerState.channelMode == .spatialMultichannel) ? .on : .off
            return hasMedia
        case #selector(toggleSkipSilencesMenuAction(_:)):
            menuItem.state = (windowController?.session.skipSilenceEnabled ?? false) ? .on : .off
            return hasMedia
        case #selector(toggleWaveformMenuAction(_:)):
            menuItem.state = (windowController?.hudModel.showWaveform ?? true) ? .on : .off
            return true
        case #selector(togglePlaylistMenuAction(_:)):
            menuItem.state = (windowController?.hudModel.isPlaylistVisible ?? false) ? .on : .off
            return hasMedia
        case #selector(toggleStatsMenuAction(_:)):
            menuItem.state = (windowController?.hudModel.showStatsOverlay ?? false) ? .on : .off
            return hasMedia
        case #selector(toggleColorScopesMenuAction(_:)):
            menuItem.state = (windowController?.hudModel.showColorScopes ?? false) ? .on : .off
            return hasMedia
        case #selector(skipIntroMenuAction(_:)):
            return hasMedia && (windowController?.session.skipIntroTarget != nil)
        case #selector(togglePiPMenuAction(_:)):
            return hasMedia || (windowController?.hudModel.isPiPActive ?? false)
        case #selector(skipForwardMenuAction(_:)),
             #selector(skipBackwardMenuAction(_:)),
             #selector(fineSeekForwardMenuAction(_:)),
             #selector(fineSeekBackwardMenuAction(_:)),
             #selector(stepForwardFrameMenuAction(_:)),
             #selector(stepBackwardFrameMenuAction(_:)),
             #selector(nextChapterMenuAction(_:)),
             #selector(previousChapterMenuAction(_:)),
             #selector(increaseSpeedMenuAction(_:)),
             #selector(decreaseSpeedMenuAction(_:)),
             #selector(resetSpeedMenuAction(_:)),
             #selector(captureScreenshotMenuAction(_:)),
             #selector(exportSelectionMenuAction(_:)),
             #selector(cycleAspectRatioMenuAction(_:)),
             #selector(selectAspectRatioMenuAction(_:)),
             #selector(selectScalingModeMenuAction(_:)),
             #selector(cycleAudioTrackMenuAction(_:)),
             #selector(volumeUpMenuAction(_:)),
             #selector(volumeDownMenuAction(_:)),
             #selector(audioDelayEarlierMenuAction(_:)),
             #selector(audioDelayLaterMenuAction(_:)),
             #selector(resetAudioDelayMenuAction(_:)),
             #selector(cycleSubtitleTrackMenuAction(_:)),
             #selector(openSecondarySubtitleMenuAction(_:)),
             #selector(toggleSubtitleSearchMenuAction(_:)),
             #selector(openAISubtitleMenuAction(_:)),
             #selector(subtitleDelayEarlierMenuAction(_:)),
             #selector(subtitleDelayLaterMenuAction(_:)),
             #selector(resetSubtitleDelayMenuAction(_:)),
             #selector(toggleWatchPartyMenuAction(_:)):
            return hasMedia
        case #selector(nextTrackMenuAction(_:)):
            return windowController?.playlist.hasNext ?? false
        case #selector(previousTrackMenuAction(_:)):
            return windowController?.playlist.hasPrevious ?? false
        default:
            return true
        }
    }

    // MARK: - NSMenuDelegate Dynamic Menus

    func menuNeedsUpdate(_ menu: NSMenu) {
        let session = windowController?.session

        if menu === aspectRatioMenu {
            menu.removeAllItems()
            menu.addItem(makeMenuItem(title: "Next Screen Fit", action: #selector(cycleAspectRatioMenuAction(_:)), key: "r"))
            menu.addItem(.separator())
            let active = session?.aspectRatioMode ?? .original
            for mode in VideoAspectRatioMode.allCases {
                let item = makeMenuItem(title: mode.displayName, action: #selector(selectAspectRatioMenuAction(_:)), representedObject: mode.rawValue)
                item.state = (mode == active) ? .on : .off
                menu.addItem(item)
            }
            return
        }

        if menu === upscalingMenu {
            menu.removeAllItems()
            let active = session?.scalingMode ?? .bicubic
            for mode in VideoScalingMode.allCases {
                let item = makeMenuItem(title: mode.displayName, action: #selector(selectScalingModeMenuAction(_:)), representedObject: mode.rawValue)
                item.state = (mode == active) ? .on : .off
                menu.addItem(item)
            }
            return
        }

        if menu === speedMenu {
            menu.removeAllItems()
            let current = session?.playbackRate ?? 1.0
            for rate in [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0] {
                let label = rate == floor(rate) ? String(format: "%.0fx", rate) : String(format: "%.2gx", rate)
                let item = makeMenuItem(title: label, action: #selector(selectSpeedPresetMenuAction(_:)), representedObject: rate)
                item.state = abs(current - rate) < 0.01 ? .on : .off
                menu.addItem(item)
            }
            return
        }

        if menu === audioTrackMenu {
            menu.removeAllItems()
            let tracks = session?.metadata?.audioTracks ?? []
            if tracks.isEmpty {
                let empty = NSMenuItem(title: "No Audio Tracks", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
                return
            }
            for track in tracks {
                let item = makeMenuItem(title: track.displayName, action: #selector(selectAudioTrackMenuAction(_:)), representedObject: track.id)
                item.state = (track.id == session?.selectedAudioTrackID) ? .on : .off
                menu.addItem(item)
            }
            return
        }

        if menu === subtitleTrackMenu {
            menu.removeAllItems()
            let offItem = makeMenuItem(title: "Off", action: #selector(selectSubtitleTrackMenuAction(_:)), representedObject: Int32(-1))
            offItem.state = ((session?.selectedSubtitleTrackID ?? -1) < 0 && session?.externalSubtitleURL == nil) ? .on : .off
            menu.addItem(offItem)

            if let tracks = session?.metadata?.subtitleTracks, !tracks.isEmpty {
                menu.addItem(.separator())
                for track in tracks {
                    let item = makeMenuItem(title: track.displayName, action: #selector(selectSubtitleTrackMenuAction(_:)), representedObject: track.id)
                    item.state = (track.id == session?.selectedSubtitleTrackID) ? .on : .off
                    menu.addItem(item)
                }
            }

            if let extTracks = session?.externalSubtitleTracks, !extTracks.isEmpty {
                menu.addItem(.separator())
                for ext in extTracks {
                    let item = makeMenuItem(title: ext.displayName, action: #selector(selectExternalSubtitleMenuAction(_:)), representedObject: ext.url)
                    item.state = (session?.externalSubtitleURL?.standardizedFileURL == ext.url.standardizedFileURL) ? .on : .off
                    menu.addItem(item)
                }
            }
            return
        }

        if menu === subtitleFontMenu {
            menu.removeAllItems()
            let active = session?.subtitleFontStyle ?? .avenirNext
            for style in SubtitleFontStyle.allCases {
                let item = makeMenuItem(title: style.displayName, action: #selector(selectSubtitleFontMenuAction(_:)), representedObject: style.rawValue)
                item.state = (style == active) ? .on : .off
                menu.addItem(item)
            }
            return
        }

        if menu === subtitleBackdropMenu {
            menu.removeAllItems()
            let active = session?.subtitleBackgroundStyle ?? .shadow
            for style in SubtitleBackgroundStyle.allCases {
                let item = makeMenuItem(title: style.displayName, action: #selector(selectSubtitleBackdropMenuAction(_:)), representedObject: style.rawValue)
                item.state = (style == active) ? .on : .off
                menu.addItem(item)
            }
            return
        }

        if menu === subtitleSizeMenu {
            menu.removeAllItems()
            let current = session?.subtitleScale ?? 1.0
            for (scale, title) in [(Float(0.85), "Small"), (Float(1.0), "Medium"), (Float(1.25), "Large")] {
                let item = makeMenuItem(title: title, action: #selector(selectSubtitleSizeMenuAction(_:)), representedObject: scale)
                item.state = abs(current - scale) < 0.05 ? .on : .off
                menu.addItem(item)
            }
            return
        }

        guard menu === openRecentMenu else { return }
        menu.removeAllItems()

        let entries = windowController?.recentHistoryEntries ?? []
        if entries.isEmpty {
            let emptyItem = NSMenuItem(title: "No Recent Files", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
            return
        }

        for entry in entries {
            let title: String
            if entry.hasResumePosition {
                let total = Int(entry.lastPosition.rounded(.down))
                let h = total / 3600
                let m = (total % 3600) / 60
                let s = total % 60
                let stamp = h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
                title = "\(entry.fileName) (Resume \(stamp))"
            } else {
                title = entry.fileName
            }
            let item = makeMenuItem(title: title, action: #selector(openRecentItemAction(_:)), representedObject: entry.url)
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(makeMenuItem(title: "Clear Recent", action: #selector(clearRecentMenuAction(_:))))
    }
}
