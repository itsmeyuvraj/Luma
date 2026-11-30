import AppKit
import SwiftUI

/// Procedural anisotropic brushed-aluminum texture generated once and tiled cleanly across metal surfaces.
enum BrushedMetalTexture {
    static let tileSize = CGSize(width: 512, height: 256)

    static let sharedImage: NSImage = {
        let width = Int(tileSize.width)
        let height = Int(tileSize.height)
        var pixels = [UInt8](repeating: 128, count: width * height)

        // Deterministic LCG PRNG so grain is crisp and identical across launches.
        var seed: UInt64 = 0x4C55_4D41_4D45_5441
        @inline(__always)
        func nextRandom() -> UInt64 {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return seed >> 32
        }

        // Base subtle per-row anodized band variation.
        for y in 0..<height {
            let rowBias = Int(nextRandom() % 13) - 6
            let base = max(96, min(160, 128 + rowBias))
            let rowStart = y * width
            for x in 0..<width {
                let fine = Int(nextRandom() % 7) - 3
                pixels[rowStart + x] = UInt8(max(0, min(255, base + fine)))
            }
        }

        // Long horizontal hairline brush strokes wrapping cleanly across tile boundaries.
        for _ in 0..<2400 {
            let y = Int(nextRandom() % UInt64(height))
            let startX = Int(nextRandom() % UInt64(width))
            let length = 48 + Int(nextRandom() % 220)
            let isHighlight = (nextRandom() & 1) == 0
            let delta = isHighlight ? (6 + Int(nextRandom() % 14)) : -(6 + Int(nextRandom() % 14))
            let rowStart = y * width

            for step in 0..<length {
                let x = (startX + step) % width
                let edgeFade = min(step + 1, length - step)
                let scale = edgeFade < 8 ? Double(edgeFade) / 8.0 : 1.0
                let current = Int(pixels[rowStart + x])
                let nextVal = current + Int((Double(delta) * scale).rounded())
                pixels[rowStart + x] = UInt8(max(0, min(255, nextVal)))
            }
        }

        let data = Data(pixels)
        if let provider = CGDataProvider(data: data as CFData),
           let cgImage = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
           ) {
            return NSImage(cgImage: cgImage, size: tileSize)
        }
        return NSImage(size: tileSize)
    }()
}

enum MetalElevation {
    case chassis
    case panel
    case card
    case raised
    case recessed
    case pill

    var baseOpacity: Double {
        switch self {
        case .chassis: return 1.0
        case .panel: return 0.90
        case .card: return 0.92
        case .raised: return 0.96
        case .recessed: return 0.88
        case .pill: return 0.88
        }
    }

    var gradientStops: [Gradient.Stop] {
        switch self {
        case .chassis:
            return [
                .init(color: Color(red: 0.145, green: 0.155, blue: 0.175), location: 0.0),
                .init(color: Color(red: 0.105, green: 0.112, blue: 0.128), location: 0.32),
                .init(color: Color(red: 0.075, green: 0.080, blue: 0.092), location: 0.72),
                .init(color: Color(red: 0.055, green: 0.058, blue: 0.068), location: 1.0)
            ]
        case .panel:
            return [
                .init(color: Color(red: 0.235, green: 0.250, blue: 0.278), location: 0.0),
                .init(color: Color(red: 0.185, green: 0.198, blue: 0.222), location: 0.26),
                .init(color: Color(red: 0.132, green: 0.141, blue: 0.160), location: 0.68),
                .init(color: Color(red: 0.102, green: 0.108, blue: 0.124), location: 1.0)
            ]
        case .card:
            return [
                .init(color: Color(red: 0.205, green: 0.218, blue: 0.244), location: 0.0),
                .init(color: Color(red: 0.155, green: 0.166, blue: 0.188), location: 0.45),
                .init(color: Color(red: 0.118, green: 0.126, blue: 0.144), location: 1.0)
            ]
        case .raised:
            return [
                .init(color: Color(red: 0.340, green: 0.358, blue: 0.392), location: 0.0),
                .init(color: Color(red: 0.265, green: 0.282, blue: 0.312), location: 0.48),
                .init(color: Color(red: 0.195, green: 0.208, blue: 0.232), location: 1.0)
            ]
        case .recessed:
            return [
                .init(color: Color(red: 0.080, green: 0.086, blue: 0.098), location: 0.0),
                .init(color: Color(red: 0.105, green: 0.112, blue: 0.126), location: 0.65),
                .init(color: Color(red: 0.130, green: 0.138, blue: 0.154), location: 1.0)
            ]
        case .pill:
            return [
                .init(color: Color(red: 0.250, green: 0.266, blue: 0.296), location: 0.0),
                .init(color: Color(red: 0.160, green: 0.172, blue: 0.194), location: 1.0)
            ]
        }
    }

    var grainOpacity: Double {
        switch self {
        case .chassis: return 0.14
        case .panel: return 0.14
        case .card: return 0.12
        case .raised: return 0.16
        case .recessed: return 0.08
        case .pill: return 0.11
        }
    }

    var topBevelOpacity: Double {
        switch self {
        case .chassis: return 0.0
        case .panel: return 0.32
        case .card: return 0.26
        case .raised: return 0.45
        case .recessed: return 0.04
        case .pill: return 0.32
        }
    }
}

/// Full-window brushed gunmetal studio backdrop shown behind the startup screen when idle.
struct BrushedMetalBackdrop: View {
    var body: some View {
        ZStack {
            LinearGradient(
                stops: MetalElevation.chassis.gradientStops,
                startPoint: .top,
                endPoint: .bottom
            )

            // Broad anisotropic aluminum studio sweep across the chassis.
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .white.opacity(0.045), location: 0.35),
                    .init(color: .white.opacity(0.015), location: 0.55),
                    .init(color: .black.opacity(0.28), location: 1.0)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            RadialGradient(
                colors: [
                    Color(red: 0.36, green: 0.42, blue: 0.52).opacity(0.16),
                    .clear
                ],
                center: .center,
                startRadius: 20,
                endRadius: 560
            )
        }
        .overlay {
            Image(nsImage: BrushedMetalTexture.sharedImage)
                .resizable(resizingMode: .tile)
                .blendMode(.overlay)
                .opacity(MetalElevation.chassis.grainOpacity)
        }
        .clipped()
        .ignoresSafeArea()
    }
}

struct BrushedMetalSurfaceModifier<S: InsettableShape>: ViewModifier {
    let shape: S
    let elevation: MetalElevation
    let translucent: Bool
    let includeGrain: Bool
    let highlighted: Bool
    let showsShadow: Bool

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    if translucent {
                        shape.fill(.ultraThinMaterial)
                    }

                    shape.fill(
                        LinearGradient(
                            stops: elevation.gradientStops,
                            startPoint: .top,
                            endPoint: .bottom
                        )
                        .opacity(elevation.baseOpacity)
                    )

                    // Subtle diagonal milled metal sheen.
                    shape.fill(
                        LinearGradient(
                            colors: [
                                .white.opacity(highlighted ? 0.14 : 0.065),
                                .clear,
                                .black.opacity(0.18)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )

                    if includeGrain {
                        GeometryReader { proxy in
                            Image(nsImage: BrushedMetalTexture.sharedImage)
                                .resizable(resizingMode: .tile)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .blendMode(.overlay)
                                .opacity(elevation.grainOpacity)
                        }
                    }
                }
                .clipShape(shape)
            }
            .overlay {
                ZStack {
                    // Inner machined chamfer catchlight (brighter along top edge).
                    shape
                        .inset(by: 0.85)
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: .white.opacity(highlighted ? min(0.55, elevation.topBevelOpacity + 0.16) : elevation.topBevelOpacity), location: 0.0),
                                    .init(color: .white.opacity(0.08), location: 0.45),
                                    .init(color: elevation == .recessed ? .white.opacity(0.12) : .black.opacity(0.28), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )

                    // Crisp outer dark anodized rim.
                    shape
                        .strokeBorder(.black.opacity(0.68), lineWidth: 1)
                }
                .allowsHitTesting(false)
            }
            .shadow(
                color: showsShadow ? .black.opacity(0.58) : .clear,
                radius: showsShadow ? 22 : 0,
                y: showsShadow ? 10 : 0
            )
    }
}

/// Horizontal etched CNC groove divider for machined aluminum panels.
struct EtchedMetalDivider: View {
    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(.black.opacity(0.65))
                .frame(height: 1)
            Rectangle()
                .fill(.white.opacity(0.13))
                .frame(height: 1)
        }
    }
}

extension View {
    func brushedMetalSurface(
        _ elevation: MetalElevation = .panel,
        cornerRadius: CGFloat = 20,
        translucent: Bool = true,
        includeGrain: Bool = true,
        highlighted: Bool = false,
        showsShadow: Bool = true
    ) -> some View {
        modifier(BrushedMetalSurfaceModifier(
            shape: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous),
            elevation: elevation,
            translucent: translucent,
            includeGrain: includeGrain,
            highlighted: highlighted,
            showsShadow: showsShadow
        ))
    }

    func brushedMetalCapsule(
        _ elevation: MetalElevation = .pill,
        translucent: Bool = true,
        includeGrain: Bool = true,
        highlighted: Bool = false,
        showsShadow: Bool = true
    ) -> some View {
        modifier(BrushedMetalSurfaceModifier(
            shape: Capsule(),
            elevation: elevation,
            translucent: translucent,
            includeGrain: includeGrain,
            highlighted: highlighted,
            showsShadow: showsShadow
        ))
    }

    func recessedMetalGroove(cornerRadius: CGFloat = 4) -> some View {
        self
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.black.opacity(0.62))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [.black.opacity(0.7), .white.opacity(0.18)],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 0.75
                    )
            )
    }
}

/// Machined satin chrome-steel circular knob shared across timelines and sliders.
struct MachinedThumbKnob: View {
    var diameter: CGFloat = 13
    var isActive: Bool = false

    var body: some View {
        Circle()
            .fill(
                LinearGradient(
                    colors: [
                        Color(white: 0.98),
                        Color(white: 0.78),
                        Color(white: 0.54)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .frame(width: diameter, height: diameter)
            .overlay {
                Circle()
                    .inset(by: 0.75)
                    .strokeBorder(.white.opacity(isActive ? 0.85 : 0.55), lineWidth: 0.75)
            }
            .overlay {
                Circle()
                    .strokeBorder(.black.opacity(0.6), lineWidth: 0.75)
            }
            .shadow(color: .black.opacity(0.55), radius: isActive ? 4 : 2.5, y: 1.5)
    }
}

/// Recessed-well hover/press styling for transport & toolbar icons inside brushed metal panels.
struct MetalIconButtonStyle: ButtonStyle {
    var size: CGFloat = 30
    var cornerRadius: CGFloat = 8
    var isActive: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        MetalIconButtonContent(
            configuration: configuration,
            size: size,
            cornerRadius: cornerRadius,
            isActive: isActive
        )
    }

    private struct MetalIconButtonContent: View {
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
                            .fill(.black.opacity(0.42))
                            .overlay(
                                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                    .strokeBorder(.white.opacity(0.14), lineWidth: 0.75)
                            )
                    } else if isActive || isHovering {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        .white.opacity(isActive ? 0.20 : 0.14),
                                        .white.opacity(isActive ? 0.09 : 0.04)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                                    .strokeBorder(.white.opacity(isActive ? 0.28 : 0.16), lineWidth: 0.75)
                            )
                    }
                }
                .foregroundStyle(isActive ? Color.white : Color.white.opacity(isHovering ? 1.0 : 0.86))
                .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
                .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: isHovering)
                .onHover { isHovering = $0 }
        }
    }
}

/// Recessed-well primary transport dome button (Play/Pause) with machined bevels.
struct MetalTransportButtonStyle: ButtonStyle {
    var diameter: CGFloat = 38

    func makeBody(configuration: Configuration) -> some View {
        MetalTransportContent(configuration: configuration, diameter: diameter)
    }

    private struct MetalTransportContent: View {
        let configuration: Configuration
        let diameter: CGFloat
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .frame(width: diameter, height: diameter)
                .background {
                    Circle()
                        .fill(
                            LinearGradient(
                                stops: configuration.isPressed
                                    ? [
                                        .init(color: Color(white: 0.20), location: 0.0),
                                        .init(color: Color(white: 0.30), location: 1.0)
                                    ]
                                    : [
                                        .init(color: Color(white: isHovering ? 0.44 : 0.37), location: 0.0),
                                        .init(color: Color(white: isHovering ? 0.29 : 0.24), location: 0.52),
                                        .init(color: Color(white: isHovering ? 0.22 : 0.18), location: 1.0)
                                    ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                    .overlay {
                        GeometryReader { proxy in
                            Image(nsImage: BrushedMetalTexture.sharedImage)
                                .resizable(resizingMode: .tile)
                                .frame(width: proxy.size.width, height: proxy.size.height)
                                .blendMode(.overlay)
                                .opacity(0.18)
                        }
                    }
                    .clipShape(Circle())
                }
                .overlay {
                    Circle()
                        .inset(by: 0.75)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    .white.opacity(configuration.isPressed ? 0.15 : 0.55),
                                    .white.opacity(0.10),
                                    .black.opacity(0.45)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                }
                .overlay {
                    Circle()
                        .strokeBorder(.black.opacity(0.75), lineWidth: 1)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(configuration.isPressed ? 0.25 : 0.5), radius: configuration.isPressed ? 2 : 5, y: configuration.isPressed ? 1 : 2.5)
                .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
                .onHover { isHovering = $0 }
        }
    }
}

/// Brushed steel action button for prominent actions like "Open Media File…".
struct MetalActionButtonStyle: ButtonStyle {
    var prominent: Bool = true

    func makeBody(configuration: Configuration) -> some View {
        MetalActionContent(configuration: configuration, prominent: prominent)
    }

    private struct MetalActionContent: View {
        let configuration: Configuration
        let prominent: Bool
        @State private var isHovering = false

        var body: some View {
            configuration.label
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white.opacity(prominent ? 0.96 : 0.84))
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background {
                    let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                    shape
                        .fill(
                            LinearGradient(
                                colors: prominent
                                    ? [
                                        Color(white: isHovering ? 0.40 : 0.34),
                                        Color(white: isHovering ? 0.26 : 0.22),
                                        Color(white: 0.18)
                                    ]
                                    : [
                                        Color(white: isHovering ? 0.24 : 0.20),
                                        Color(white: 0.14)
                                    ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .overlay {
                            GeometryReader { proxy in
                                Image(nsImage: BrushedMetalTexture.sharedImage)
                                    .resizable(resizingMode: .tile)
                                    .frame(width: proxy.size.width, height: proxy.size.height)
                                    .blendMode(.overlay)
                                    .opacity(0.15)
                            }
                        }
                        .clipShape(shape)
                }
                .overlay {
                    let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
                    shape
                        .inset(by: 0.75)
                        .strokeBorder(
                            LinearGradient(
                                colors: [
                                    .white.opacity(configuration.isPressed ? 0.15 : (prominent ? 0.44 : 0.25)),
                                    .black.opacity(0.32)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.9
                        )
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(.black.opacity(0.72), lineWidth: 1)
                }
                .shadow(color: .black.opacity(0.45), radius: configuration.isPressed ? 1 : 4, y: configuration.isPressed ? 0 : 2)
                .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
                .opacity(configuration.isPressed ? 0.9 : 1.0)
                .onHover { isHovering = $0 }
        }
    }
}
