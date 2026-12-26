import AppKit
import SwiftUI

/// Native macOS dark frosted vibrancy wrapper (`NSVisualEffectView`) matching IINA's translucent HUD chrome.
struct VisualEffectBlur: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    var blendingMode: NSVisualEffectView.BlendingMode = .withinWindow
    var state: NSVisualEffectView.State = .active

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = state
        view.appearance = NSAppearance(named: .darkAqua)
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        if nsView.material != material {
            nsView.material = material
        }
        if nsView.blendingMode != blendingMode {
            nsView.blendingMode = blendingMode
        }
        if nsView.state != state {
            nsView.state = state
        }
    }
}

enum IINASurfaceTone {
    case panel
    case card
    case raised
    case recessed
    case pill

    var tintOpacity: Double {
        switch self {
        case .panel: return 0.34
        case .card: return 0.28
        case .raised: return 0.22
        case .recessed: return 0.36
        case .pill: return 0.38
        }
    }

    var borderOpacity: Double {
        switch self {
        case .panel: return 0.16
        case .card: return 0.12
        case .raised: return 0.18
        case .recessed: return 0.10
        case .pill: return 0.14
        }
    }
}

/// Clean dark macOS window backdrop inspired by IINA's Welcome & Shortcuts windows.
struct IINAWindowBackdrop: View {
    var body: some View {
        ZStack {
            VisualEffectBlur(material: .underWindowBackground, blendingMode: .withinWindow)
            LinearGradient(
                colors: [
                    Color(red: 0.125, green: 0.130, blue: 0.142),
                    Color(red: 0.095, green: 0.098, blue: 0.108)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .opacity(0.88)
        }
        .ignoresSafeArea()
    }
}

struct IINAFrostedSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let tone: IINASurfaceTone
    let translucent: Bool
    let highlighted: Bool
    let showsShadow: Bool

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if translucent {
                        VisualEffectBlur(material: .hudWindow, blendingMode: .withinWindow)
                        shape.fill(Color(white: 0.09).opacity(highlighted ? 0.16 : tone.tintOpacity))
                    } else {
                        shape.fill(
                            Color(white: highlighted ? 0.21 : 0.145)
                                .opacity(tone == .recessed ? 0.72 : 0.94)
                        )
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                shape
                    .strokeBorder(
                        .white.opacity(highlighted ? min(0.28, tone.borderOpacity + 0.10) : tone.borderOpacity),
                        lineWidth: 0.75
                    )
                    .allowsHitTesting(false)
            }
            .shadow(
                color: showsShadow ? .black.opacity(0.38) : .clear,
                radius: showsShadow ? 18 : 0,
                y: showsShadow ? 8 : 0
            )
    }
}

/// Subtle 0.5pt hairline divider matching native macOS dark vibrancy panels.
struct HairlineDivider: View {
    var opacity: Double = 0.10

    var body: some View {
        Rectangle()
            .fill(.white.opacity(opacity))
            .frame(height: 0.75)
    }
}

extension View {
    func frostedSurface(
        _ tone: IINASurfaceTone = .panel,
        cornerRadius: CGFloat = 12,
        translucent: Bool = true,
        highlighted: Bool = false,
        showsShadow: Bool = true
    ) -> some View {
        modifier(IINAFrostedSurfaceModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            tone: tone,
            translucent: translucent,
            highlighted: highlighted,
            showsShadow: showsShadow
        ))
    }

    func frostedCapsule(
        _ tone: IINASurfaceTone = .pill,
        translucent: Bool = true,
        highlighted: Bool = false,
        showsShadow: Bool = true
    ) -> some View {
        modifier(IINAFrostedSurfaceModifier(
            shape: Capsule(),
            tone: tone,
            translucent: translucent,
            highlighted: highlighted,
            showsShadow: showsShadow
        ))
    }

    func frostedInputGroove(cornerRadius: CGFloat = 8) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.white.opacity(0.08))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.75)
            )
    }
}

/// Minimal flat white circular slider thumb used across IINA-style timeline and volume sliders.
struct CleanSliderThumb: View {
    var diameter: CGFloat = 11
    var isActive: Bool = false

    var body: some View {
        Circle()
            .fill(Color.white.opacity(isActive ? 1.0 : 0.94))
            .frame(width: diameter, height: diameter)
            .shadow(color: .black.opacity(0.42), radius: isActive ? 3.5 : 2, y: 1)
    }
}

/// Borderless frosted icon button style with soft hover highlight and accent tint when active.
struct IINAIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28
    var cornerRadius: CGFloat = 7
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        IINAIconButtonContent(
            configuration: configuration,
            size: size,
            cornerRadius: cornerRadius,
            isActive: isActive
        )
    }

    private struct IINAIconButtonContent: View {
        let configuration: Configuration
        let size: CGFloat
        let cornerRadius: CGFloat
        let isActive: Bool
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .frame(width: size, height: size)
                .background {
                    if configuration.isPressed {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.white.opacity(0.20))
                    } else if isHovering {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(.white.opacity(0.12))
                    } else if isActive {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.accentColor.opacity(0.18))
                    }
                }
                .foregroundStyle(isActive ? Color.accentColor : Color.white.opacity(isHovering ? 1.0 : 0.86))
                .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: isHovering)
                .onHover { isHovering = $0 }
        }
    }
}

/// Clean borderless primary play/pause glyph inside the floating OSC (no metallic dome).
struct IINATransportButtonStyle: ButtonStyle {
    var diameter: CGFloat = 34

    func makeBody(configuration: Configuration) -> some View {
        IINATransportContent(configuration: configuration, diameter: diameter)
    }

    private struct IINATransportContent: View {
        let configuration: Configuration
        let diameter: CGFloat
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .frame(width: diameter, height: diameter)
                .background {
                    if configuration.isPressed {
                        Circle().fill(.white.opacity(0.22))
                    } else if isHovering {
                        Circle().fill(.white.opacity(0.12))
                    }
                }
                .foregroundStyle(.white.opacity(isHovering ? 1.0 : 0.94))
                .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
                .onHover { isHovering = $0 }
        }
    }
}

/// Native macOS dark action button style with accent fill for primary actions.
struct IINAActionButtonStyle: ButtonStyle {
    var prominent: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        IINAActionContent(configuration: configuration, prominent: prominent)
    }

    private struct IINAActionContent: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var isHovering = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.white.opacity(isEnabled ? (prominent ? 1.0 : 0.88) : 0.42))
                .padding(.horizontal, 13)
                .padding(.vertical, 6)
                .background {
                    let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                    if prominent {
                        shape.fill(Color.accentColor.opacity(configuration.isPressed ? 0.78 : (isHovering ? 0.95 : 0.86)))
                    } else {
                        shape.fill(.white.opacity(configuration.isPressed ? 0.18 : (isHovering ? 0.14 : 0.09)))
                    }
                }
                .overlay {
                    if !prominent {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(.white.opacity(0.12), lineWidth: 0.75)
                    }
                }
                .scaleEffect(isEnabled && configuration.isPressed ? 0.97 : 1.0)
                .opacity(isEnabled ? 1.0 : 0.55)
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
                .onHover { isHovering = isEnabled && $0 }
        }
    }
}
