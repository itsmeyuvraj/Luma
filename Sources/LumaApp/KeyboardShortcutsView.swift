import AppKit
import SwiftUI

struct ShortcutItem: Identifiable {
    let id = UUID()
    let title: String
    let keys: [String]
}

struct ShortcutSection: Identifiable {
    let id = UUID()
    let title: String
    let icon: String
    let items: [ShortcutItem]
}

enum LumaShortcutsCatalog {
    static let sections: [ShortcutSection] = [
        ShortcutSection(
            title: "Playback & Navigation",
            icon: "play.circle",
            items: [
                ShortcutItem(title: "Play / Pause", keys: ["Space"]),
                ShortcutItem(title: "Skip Forward / Back 5s", keys: ["←", "→"]),
                ShortcutItem(title: "Fine Seek ±1s", keys: ["⇧", "← / →"]),
                ShortcutItem(title: "Frame Step Back / Forward", keys: [",", "."]),
                ShortcutItem(title: "Previous / Next Chapter", keys: ["⌥", "← / →"]),
                ShortcutItem(title: "Skip Intro / Outro", keys: ["K"]),
                ShortcutItem(title: "A-B Loop Mark / Clear", keys: ["L"]),
                ShortcutItem(title: "Speed Slower / Faster", keys: ["[", "]"]),
                ShortcutItem(title: "Reset Playback Speed (1.0x)", keys: ["⌫"])
            ]
        ),
        ShortcutSection(
            title: "Video & Display",
            icon: "rectangle.on.rectangle",
            items: [
                ShortcutItem(title: "Toggle Fullscreen", keys: ["F"]),
                ShortcutItem(title: "Double-Click Video Fullscreen", keys: ["2× Click"]),
                ShortcutItem(title: "Picture in Picture", keys: ["⌥", "⌘", "P"]),
                ShortcutItem(title: "Cycle Aspect Ratio", keys: ["R"]),
                ShortcutItem(title: "Toggle Pipeline Stats", keys: ["I"]),
                ShortcutItem(title: "Real-Time GPU Color Scopes", keys: ["⌥", "I"])
            ]
        ),
        ShortcutSection(
            title: "Audio & Subtitles",
            icon: "captions.bubble",
            items: [
                ShortcutItem(title: "Volume Up / Down", keys: ["↑", "↓"]),
                ShortcutItem(title: "Mute / Unmute", keys: ["M"]),
                ShortcutItem(title: "Cycle Audio Track", keys: ["A"]),
                ShortcutItem(title: "Audio Sync Delay ±50ms", keys: ["B", "N"]),
                ShortcutItem(title: "Cycle Subtitle Track", keys: ["S"]),
                ShortcutItem(title: "Subtitle Timing ±0.1s", keys: ["G", "H"]),
                ShortcutItem(title: "Search Subtitles & Chapters", keys: ["⌘", "F"]),
                ShortcutItem(title: "Word Dictionary Lookup", keys: ["⌥", "Click"])
            ]
        ),
        ShortcutSection(
            title: "Files, Playlist & App",
            icon: "folder",
            items: [
                ShortcutItem(title: "Open Media File", keys: ["⌘", "O"]),
                ShortcutItem(title: "Open Media (Quick Key)", keys: ["O"]),
                ShortcutItem(title: "Toggle Playlist Drawer", keys: ["P"]),
                ShortcutItem(title: "Save HDR/SDR Screenshot", keys: ["⌘", "S"]),
                ShortcutItem(title: "Export A-B Loop Clip / GIF", keys: ["⇧", "⌘", "E"]),
                ShortcutItem(title: "LAN Watch Together", keys: ["⌘", "⇧", "W"]),
                ShortcutItem(title: "Keyboard Shortcuts", keys: ["⌘", "/"]),
                ShortcutItem(title: "Quit Luma", keys: ["⌘", "Q"])
            ]
        )
    ]
}

struct KeyboardShortcutsDialogView: View {
    let onClose: () -> Void

    private let columns = [
        GridItem(.flexible(), spacing: 14, alignment: .top),
        GridItem(.flexible(), spacing: 14, alignment: .top)
    ]

    var body: some View {
        ZStack {
            BrushedMetalBackdrop()

            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    Image(systemName: "keyboard")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(.white.opacity(0.92))
                        .frame(width: 38, height: 38)
                        .brushedMetalSurface(.raised, cornerRadius: 10, translucent: false, showsShadow: false)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keyboard Shortcuts")
                            .font(.system(size: 18, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                        Text("Every playback, audio, subtitle, and display shortcut in Luma")
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.62))
                    }

                    Spacer()

                    Button("Done", action: onClose)
                        .buttonStyle(MetalActionButtonStyle(prominent: true))
                        .keyboardShortcut(.cancelAction)
                }

                EtchedMetalDivider()

                ScrollView(.vertical, showsIndicators: true) {
                    LazyVGrid(columns: columns, spacing: 14) {
                        ForEach(LumaShortcutsCatalog.sections) { section in
                            shortcutSectionCard(section)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }
            .padding(22)
        }
        .frame(minWidth: 660, minHeight: 500)
    }

    private func shortcutSectionCard(_ section: ShortcutSection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(section.title, systemImage: section.icon)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white.opacity(0.9))

            EtchedMetalDivider()

            VStack(spacing: 7) {
                ForEach(section.items) { item in
                    HStack(spacing: 8) {
                        Text(item.title)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        HStack(spacing: 4) {
                            ForEach(Array(item.keys.enumerated()), id: \.offset) { _, key in
                                Text(key)
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.94))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2.5)
                                    .brushedMetalSurface(.recessed, cornerRadius: 5, translucent: false, showsShadow: false)
                            }
                        }
                    }
                }
            }
        }
        .padding(14)
        .brushedMetalSurface(.card, cornerRadius: 14, translucent: false, showsShadow: false)
    }
}

@MainActor
final class KeyboardShortcutsWindowController: NSWindowController {
    init() {
        let rect = NSRect(x: 0, y: 0, width: 720, height: 550)
        let window = NSWindow(
            contentRect: rect,
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Keyboard Shortcuts"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = .black
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)

        let view = KeyboardShortcutsDialogView { [weak self] in
            self?.close()
        }
        window.contentView = NSHostingView(rootView: view)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present(relativeTo parentWindow: NSWindow?) {
        guard let win = window else { return }
        if let parentWindow {
            let pf = parentWindow.frame
            let wf = win.frame
            let visible = (parentWindow.screen ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            let rawX = pf.midX - wf.width * 0.5
            let rawY = pf.midY - wf.height * 0.5
            let clampedX = max(visible.minX + 16, min(rawX, visible.maxX - wf.width - 16))
            let clampedY = max(visible.minY + 16, min(rawY, visible.maxY - wf.height - 16))
            win.setFrameOrigin(NSPoint(x: clampedX, y: clampedY))
        } else {
            win.center()
        }
        showWindow(nil)
        win.makeKeyAndOrderFront(nil)
    }
}
