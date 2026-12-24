import LumaCore
import SwiftUI

enum StudioPopoverTab: String, CaseIterable, Identifiable {
    case video = "Video"
    case audio = "Audio"
    var id: String { rawValue }
}

/// Unified Video (Aspect Ratio, Upscaling, Crop, Scopes, Shaders) & Audio (Presets, DRC, EQ) studio popover.
struct CinemaStudioPopover: View {
    @Bindable var session: MediaSession
    @Bindable var hudModel: HUDVisibilityModel
    let onSelectAspectRatio: ((VideoAspectRatioMode) -> Void)?
    let onUserInteraction: () -> Void

    @State private var selectedTab: StudioPopoverTab = .video

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack {
                Picker("", selection: $selectedTab) {
                    ForEach(StudioPopoverTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 150)

                Spacer()

                if selectedTab == .video {
                    Button("Reset") {
                        onUserInteraction()
                        session.updateVideoEnhancements(.default)
                        if let onSelectAspectRatio {
                            onSelectAspectRatio(.original)
                        } else {
                            session.setAspectRatioMode(.original)
                        }
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.small)
                } else {
                    Button("Bypass") {
                        onUserInteraction()
                        session.applyAudioPreset(.bypass)
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.small)
                }
            }

            EtchedMetalDivider()

            if selectedTab == .video {
                VideoStudioSection(
                    session: session,
                    hudModel: hudModel,
                    onSelectAspectRatio: onSelectAspectRatio,
                    onUserInteraction: onUserInteraction
                )
            } else {
                AudioStudioSection(
                    session: session,
                    hudModel: hudModel,
                    onUserInteraction: onUserInteraction
                )
            }
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(14)
        .frame(width: 348)
        .background(Color(white: 0.11).opacity(0.85))
        .preferredColorScheme(.dark)
        .onAppear { hudModel.activePopoverCount += 1 }
        .onDisappear { hudModel.activePopoverCount = max(0, hudModel.activePopoverCount - 1) }
    }
}

private struct VideoStudioSection: View {
    @Bindable var session: MediaSession
    @Bindable var hudModel: HUDVisibilityModel
    let onSelectAspectRatio: ((VideoAspectRatioMode) -> Void)?
    let onUserInteraction: () -> Void

    var body: some View {
        let enh = session.videoEnhancements
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Aspect Ratio")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Picker("", selection: Binding(
                    get: { session.aspectRatioMode },
                    set: { mode in
                        onUserInteraction()
                        if let onSelectAspectRatio {
                            onSelectAspectRatio(mode)
                        } else {
                            session.setAspectRatioMode(mode)
                        }
                    }
                )) {
                    ForEach(VideoAspectRatioMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 155)
            }

            HStack {
                Text("Upscaling")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                Picker("", selection: Binding(
                    get: { session.scalingMode },
                    set: { mode in
                        onUserInteraction()
                        session.setScalingMode(mode)
                    }
                )) {
                    ForEach(VideoScalingMode.allCases) { mode in
                        if mode != .metalFX || MetalVideoRenderer.isMetalFXSupported {
                            Text(mode.shortName).tag(mode)
                        }
                    }
                }
                .labelsHidden()
                .frame(width: 155)
            }

            Toggle(isOn: Binding(
                get: { enh.autoCropBlackBars },
                set: { enabled in
                    onUserInteraction()
                    var next = enh
                    next.autoCropBlackBars = enabled
                    session.updateVideoEnhancements(next)
                }
            )) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto Cinema Black-Bar Crop")
                        .font(.system(size: 12))
                    if enh.autoCropBlackBars && session.autoCropRect != .full {
                        Text(String(format: "Cropped %.0f%% × %.0f%%", session.autoCropRect.width * 100, session.autoCropRect.height * 100))
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.orange)
                    }
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            Toggle(isOn: Binding(
                get: { hudModel.showColorScopes },
                set: { enabled in
                    onUserInteraction()
                    hudModel.showColorScopes = enabled
                    session.requestImmediateRedraw()
                }
            )) {
                Text("Real-Time Luma / RGB Scopes (⌥I)")
                    .font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            EtchedMetalDivider()

            shaderSliderRow(title: "8-Bit Deband", value: enh.debandStrength) { val in
                var next = enh
                next.debandStrength = val
                session.updateVideoEnhancements(next)
            }

            shaderSliderRow(title: "CAS Sharpen", value: enh.casSharpness) { val in
                var next = enh
                next.casSharpness = val
                session.updateVideoEnhancements(next)
            }

            shaderSliderRow(title: "Anime Line Restore", value: enh.animeRestoreStrength) { val in
                var next = enh
                next.animeRestoreStrength = val
                session.updateVideoEnhancements(next)
            }
        }
    }

    private func shaderSliderRow(
        title: String,
        value: Float,
        onChange: @escaping (Float) -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.white.opacity(0.82))
                Spacer()
                Text("\(Int((value * 100).rounded()))%")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.65))
            }
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { newVal in
                        onUserInteraction()
                        onChange(Float(newVal))
                    }
                ),
                in: 0...1
            )
            .controlSize(.small)
        }
    }
}

private struct AudioStudioSection: View {
    @Bindable var session: MediaSession
    @Bindable var hudModel: HUDVisibilityModel
    let onUserInteraction: () -> Void

    var body: some View {
        let state = session.audioMixerState
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                ForEach(AudioPreset.allCases) { preset in
                    let active = (state.preset == preset)
                    Button(presetLabel(preset)) {
                        onUserInteraction()
                        session.applyAudioPreset(preset)
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: active))
                    .controlSize(.small)
                }
            }

            EtchedMetalDivider()

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Preamp Boost")
                        .font(.system(size: 11.5))
                    Spacer()
                    Text(String(format: "%+.1f dB", state.preampDB))
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.68))
                }
                Slider(
                    value: Binding(
                        get: { Double(state.preampDB) },
                        set: { val in
                            onUserInteraction()
                            var next = state
                            next.preampDB = Float(val)
                            session.updateAudioMixerState(next)
                        }
                    ),
                    in: -12...12,
                    step: 0.5
                )
                .controlSize(.small)

                Toggle("Night-Mode DRC + Soft Limiter", isOn: Binding(
                    get: { state.nightModeDRC },
                    set: { on in
                        onUserInteraction()
                        var next = state
                        next.nightModeDRC = on
                        session.updateAudioMixerState(next)
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle("Multichannel Spatial Pass-Through (5.1/7.1)", isOn: Binding(
                    get: { state.channelMode == .spatialMultichannel },
                    set: { on in
                        onUserInteraction()
                        var next = state
                        next.channelMode = on ? .spatialMultichannel : .stereoMix
                        session.updateAudioMixerState(next)
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle("Skip Silences Automatically (2.0x)", isOn: Binding(
                    get: { session.skipSilenceEnabled },
                    set: { on in
                        onUserInteraction()
                        session.setSkipSilenceEnabled(on)
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)

                Toggle("Show Scrubber Audio Waveform", isOn: Binding(
                    get: { hudModel.showWaveform },
                    set: { enabled in
                        onUserInteraction()
                        hudModel.showWaveform = enabled
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
            }

            if state.channelMode == .stereoMix {
                EtchedMetalDivider()
                Text("5.1 / 7.1 Downmix Balance")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.7))

                mixSlider("Center Voice", value: state.downmix.centerGain, range: 0.0...2.0) { v in
                    var next = state
                    next.downmix.centerGain = v
                    session.updateAudioMixerState(next)
                }
                mixSlider("Surround", value: state.downmix.surroundGain, range: 0.0...1.6) { v in
                    var next = state
                    next.downmix.surroundGain = v
                    session.updateAudioMixerState(next)
                }
                mixSlider("LFE Bass", value: state.downmix.lfeGain, range: 0.0...1.5) { v in
                    var next = state
                    next.downmix.lfeGain = v
                    session.updateAudioMixerState(next)
                }
            }

            EtchedMetalDivider()

            Text("10-Band Parametric EQ")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white.opacity(0.7))

            HStack(spacing: 6) {
                ForEach(0..<10, id: \.self) { idx in
                    let gain = idx < state.bandGains.count ? state.bandGains[idx] : 0
                    VStack(spacing: 3) {
                        Text(String(format: "%+.0f", gain))
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.62))
                        GeometryReader { geo in
                            let h = geo.size.height
                            let norm = CGFloat((gain + 12.0) / 24.0)
                            ZStack(alignment: .bottom) {
                                Capsule()
                                    .fill(.white.opacity(0.12))
                                    .frame(width: 6)
                                Circle()
                                    .fill(.white)
                                    .frame(width: 10, height: 10)
                                    .offset(y: -(norm * max(1, h - 10)))
                            }
                            .frame(maxWidth: .infinity)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { drag in
                                        onUserInteraction()
                                        let ratio = 1.0 - max(0.0, min(1.0, drag.location.y / max(1, h)))
                                        var next = state
                                        guard idx < next.bandGains.count else { return }
                                        next.bandGains[idx] = Float(ratio * 24.0 - 12.0)
                                        session.updateAudioMixerState(next)
                                    }
                            )
                        }
                        .frame(height: 62)

                        Text(shortFreqLabel(AudioPreset.isoBandFrequencies[idx]))
                            .font(.system(size: 8.5, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
            }
        }
    }

    private func mixSlider(_ title: String, value: Float, range: ClosedRange<Float>, onChange: @escaping (Float) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.78))
                .frame(width: 80, alignment: .leading)
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { v in
                        onUserInteraction()
                        onChange(Float(v))
                    }
                ),
                in: Double(range.lowerBound)...Double(range.upperBound)
            )
            .controlSize(.small)
            Text(String(format: "%.2fx", value))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(.white.opacity(0.65))
                .frame(width: 38, alignment: .trailing)
        }
    }

    private func presetLabel(_ preset: AudioPreset) -> String {
        switch preset {
        case .bypass: return "Studio"
        case .dialogueBoost: return "Dialogue"
        case .nightMode: return "Night"
        case .bassCinema: return "Cinema"
        }
    }

    private func shortFreqLabel(_ hz: Float) -> String {
        hz >= 1000 ? "\(Int(hz / 1000))k" : "\(Int(hz))"
    }
}
