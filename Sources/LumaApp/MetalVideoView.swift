import AppKit
import LumaCore
import QuartzCore

private struct UncheckedDisplayLinkUpdate: @unchecked Sendable {
    let update: CAMetalDisplayLink.Update
}

@MainActor
public final class MetalPlayerNSView: NSView, CAMetalDisplayLinkDelegate {
    private let session: MediaSession
    private let renderer: MetalVideoRenderer?
    private var displayLink: CAMetalDisplayLink?
    private let onFileDropped: (URL) -> Void

    private var pausedRedrawBudget: Int = 3

    public init(session: MediaSession, onFileDropped: @escaping (URL) -> Void) {
        self.session = session
        self.renderer = MetalVideoRenderer()
        self.onFileDropped = onFileDropped
        super.init(frame: .zero)

        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL])

        if let metalLayer = self.layer as? CAMetalLayer {
            renderer?.configureLayer(metalLayer)
        }

        session.onFrameNeedsImmediateDisplay = { [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                self?.requestPausedRedraw()
            }
        }

        session.onPlaybackStateChanged = { [weak self] state in
            DispatchQueue.main.async { [weak self] in
                self?.handlePlaybackStateChange(state)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    public override func makeBackingLayer() -> CALayer {
        let metalLayer = CAMetalLayer()
        renderer?.configureLayer(metalLayer)
        return metalLayer
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            setupDisplayLinkIfNeeded()
            updateDrawableGeometry()
            requestPausedRedraw()
        } else {
            teardownDisplayLink()
        }
    }

    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableGeometry()
        requestPausedRedraw()
    }

    public override func layout() {
        super.layout()
        updateDrawableGeometry()
        requestPausedRedraw()
    }

    public func requestPausedRedraw() {
        pausedRedrawBudget = 3
        displayLink?.isPaused = false
    }

    private func handlePlaybackStateChange(_ state: PlaybackState) {
        switch state {
        case .playing, .loading:
            pausedRedrawBudget = 0
            displayLink?.isPaused = false
        case .paused, .ended, .idle, .failed:
            requestPausedRedraw()
        }
    }

    private func setupDisplayLinkIfNeeded() {
        guard displayLink == nil, let metalLayer = self.layer as? CAMetalLayer else { return }
        let link = CAMetalDisplayLink(metalLayer: metalLayer)
        link.delegate = self
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 120, preferred: 60)
        link.preferredFrameLatency = 1
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    private func teardownDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func updateDrawableGeometry() {
        guard let metalLayer = self.layer as? CAMetalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let pixelWidth = max(1, bounds.width * scale)
        let pixelHeight = max(1, bounds.height * scale)
        metalLayer.drawableSize = CGSize(width: pixelWidth, height: pixelHeight)

        let headroom = Float(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        session.updateDisplayEDRHeadroom(headroom)
    }

    nonisolated public func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        let box = UncheckedDisplayLinkUpdate(update: update)
        MainActor.assumeIsolated {
            self.render(update: box.update)
        }
    }

    private func render(update: CAMetalDisplayLink.Update) {
        guard let metalLayer = self.layer as? CAMetalLayer,
              let renderer else { return }

        let headroom = Float(window?.screen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        session.updateDisplayEDRHeadroom(headroom)

        let frame = session.frameForPresentation(atHostTime: update.targetPresentationTimestamp)
        let cue = session.currentSubtitleCueForRender()
        renderer.render(
            frame: frame,
            subtitleCue: cue,
            into: update.drawable,
            drawableSize: metalLayer.drawableSize,
            edrHeadroom: headroom,
            scalingMode: session.scalingMode,
            aspectRatioMode: session.aspectRatioMode,
            subtitleScale: session.subtitleScale,
            subtitleFontStyle: session.subtitleFontStyle,
            subtitleBackgroundStyle: session.subtitleBackgroundStyle
        )

        if session.state != .playing && session.state != .loading {
            if pausedRedrawBudget > 0 {
                pausedRedrawBudget -= 1
            }
            if pausedRedrawBudget <= 0 {
                displayLink?.isPaused = true
            }
        }
    }

    // MARK: - Drag and Drop

    public override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        extractDroppedURL(from: sender) != nil ? .copy : []
    }

    public override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let url = extractDroppedURL(from: sender) else { return false }
        onFileDropped(url)
        return true
    }

    private func extractDroppedURL(from info: NSDraggingInfo) -> URL? {
        guard let items = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [
            .urlReadingFileURLsOnly: true
        ]) as? [URL] else {
            return nil
        }
        return items.first
    }
}
