import AppKit
import CoreServices
import LumaCore
import QuartzCore
import SwiftUI

private struct UncheckedDisplayLinkUpdate: @unchecked Sendable {
    let update: CAMetalDisplayLink.Update
}

private struct UncheckedPrimarySubRectSink: @unchecked Sendable {
    weak var view: MetalPlayerNSView?
    func deliver(_ rect: CGRect?) {
        MainActor.assumeIsolated {
            view?.updatePrimarySubtitleNormalizedRect(rect)
        }
    }
}

@MainActor
public final class MetalPlayerNSView: NSView, CAMetalDisplayLinkDelegate {
    private let session: MediaSession
    private let renderer: MetalVideoRenderer?
    private var displayLink: CAMetalDisplayLink?
    private let onFileDropped: (URL) -> Void
    public var shouldCaptureScopes: (() -> Bool)?
    public var onPauseForWordLookup: (() -> Void)?

    private var pausedRedrawBudget: Int = 3
    private var lastPrimarySubNormalizedRect: CGRect?
    private var lookupPopover: NSPopover?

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

    public func teardownDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    public func updatePrimarySubtitleNormalizedRect(_ rect: CGRect?) {
        lastPrimarySubNormalizedRect = rect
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
        let secondaryCue = session.currentSecondarySubtitleCueForRender()
        let enh = session.videoEnhancements
        let crop = enh.autoCropBlackBars ? session.autoCropRect : .full
        let captureScopes = shouldCaptureScopes?() ?? false
        let weakSession = session
        let scopeHandler: (@Sendable (ColorScopeSnapshot) -> Void)?
        if captureScopes {
            scopeHandler = { @Sendable [weak weakSession] (snap: ColorScopeSnapshot) in
                weakSession?.publishColorScopes(snap)
            }
        } else {
            scopeHandler = nil
        }
        let rectSink = UncheckedPrimarySubRectSink(view: self)
        renderer.render(
            frame: frame,
            subtitleCue: cue,
            secondarySubtitleCue: secondaryCue,
            into: update.drawable,
            drawableSize: metalLayer.drawableSize,
            edrHeadroom: headroom,
            scalingMode: session.scalingMode,
            aspectRatioMode: session.aspectRatioMode,
            subtitleScale: session.subtitleScale,
            subtitleFontStyle: session.subtitleFontStyle,
            subtitleBackgroundStyle: session.subtitleBackgroundStyle,
            enhancements: enh,
            cropRect: crop,
            captureScopes: captureScopes,
            onScopeSnapshot: scopeHandler,
            onPrimarySubtitleNormalizedRect: { rect in
                rectSink.deliver(rect)
            }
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

    // MARK: - Subtitle Word Lookup (Option+Click or Direct Subtitle Word Click)

    public func handleSubtitleWordLookup(atWindowPoint windowPoint: NSPoint) -> Bool {
        guard let subRect = lastPrimarySubNormalizedRect,
              bounds.width > 0, bounds.height > 0,
              let metalLayer = self.layer as? CAMetalLayer else {
            return false
        }

        let local = convert(windowPoint, from: nil)
        let u = local.x / bounds.width
        let v = 1.0 - (local.y / bounds.height)
        guard subRect.insetBy(dx: -0.02, dy: -0.015).contains(CGPoint(x: u, y: v)) else {
            return false
        }

        let tokens = session.wordTokensForActiveSubtitle(targetDrawableWidth: metalLayer.drawableSize.width)
        guard !tokens.isEmpty else { return false }

        let subU = Float((u - subRect.minX) / max(1e-4, subRect.width))
        let subV = Float((v - subRect.minY) / max(1e-4, subRect.height))

        let hitToken = tokens.first(where: { tok in
            subU >= tok.normalizedX - 0.03 &&
            subU <= tok.normalizedX + tok.normalizedWidth + 0.03 &&
            subV >= tok.normalizedY - 0.08 &&
            subV <= tok.normalizedY + tok.normalizedHeight + 0.08
        }) ?? tokens.min(by: { a, b in
            let distA = hypot(a.normalizedX + a.normalizedWidth * 0.5 - subU, a.normalizedY + a.normalizedHeight * 0.5 - subV)
            let distB = hypot(b.normalizedX + b.normalizedWidth * 0.5 - subU, b.normalizedY + b.normalizedHeight * 0.5 - subV)
            return distA < distB
        })

        guard let word = hitToken?.word, !word.isEmpty else { return false }
        onPauseForWordLookup?()
        presentDictionaryPopover(for: word, atLocalPoint: local)
        return true
    }

    private func presentDictionaryPopover(for word: String, atLocalPoint point: NSPoint) {
        lookupPopover?.close()
        let cfWord = word as CFString
        let range = CFRange(location: 0, length: (word as NSString).length)
        let rawDefinition = DCSCopyTextDefinition(nil, cfWord, range)?.takeRetainedValue() as String?

        let content = SubtitleWordLookupPopoverView(
            word: word,
            definition: rawDefinition ?? "No local macOS Dictionary entry found for \"\(word)\"."
        )
        let popover = NSPopover()
        popover.behavior = .transient
        popover.contentViewController = NSHostingController(rootView: content)
        let anchorRect = NSRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)
        popover.show(relativeTo: anchorRect, of: self, preferredEdge: .maxY)
        lookupPopover = popover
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

private struct SubtitleWordLookupPopoverView: View {
    let word: String
    let definition: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: "character.book.closed.fill")
                    .foregroundStyle(.orange)
                Text(word)
                    .font(.system(size: 14, weight: .bold))
            }
            Divider()
            ScrollView {
                Text(definition)
                    .font(.system(size: 12))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(maxHeight: 170)
        }
        .padding(12)
        .frame(width: 300)
    }
}
