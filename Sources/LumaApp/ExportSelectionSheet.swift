import AppKit
import LumaCore
import SwiftUI

struct ExportSelectionSheet: View {
    @Bindable var session: MediaSession
    let onClose: () -> Void

    @State private var preset: ClipExportPreset = .losslessMP4
    @State private var maxHeight: Int = 720
    @State private var gifFPS: Int = 15
    @State private var burnSubtitles: Bool = true
    @State private var customStart: TimeInterval = 0
    @State private var customEnd: TimeInterval = 10

    var body: some View {
        let dur = max(0.25, customEnd - customStart)
        let sourceFPS = (session.metadata?.videoTracks.first(where: { $0.isDefault }) ?? session.metadata?.videoTracks.first)?.fps ?? 0
        let effectiveFPS: Double = preset == .animatedGIF
            ? Double(gifFPS)
            : (sourceFPS > 1 ? sourceFPS : 30.0)
        let estimatedFrames = max(1, Int((dur * effectiveFPS).rounded()))

        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Export Selection", systemImage: "scissors")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .buttonStyle(.plain)
            }

            EtchedMetalDivider()

            HStack(spacing: 12) {
                timeAdjustBox(title: "Start (A)", time: customStart) { delta in
                    let next = max(0, min(customEnd - 0.5, customStart + delta))
                    customStart = next
                    session.setABLoopRange(start: next, end: customEnd)
                }
                timeAdjustBox(title: "End (B)", time: customEnd) { delta in
                    let maxDur = max(customStart + 1.0, session.duration)
                    let next = min(maxDur, max(customStart + 0.5, customEnd + delta))
                    customEnd = next
                    session.setABLoopRange(start: customStart, end: next)
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text("Length")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.58))
                    Text(String(format: "%.1fs", dur))
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.orange)
                    Text("~\(estimatedFrames) frames")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.62))
                }
            }

            Picker("Format", selection: $preset) {
                ForEach(ClipExportPreset.allCases) { p in
                    Text(p.displayName).tag(p)
                }
            }

            if preset != .losslessMP4 && preset != .losslessMKV {
                HStack(spacing: 12) {
                    Picker("Resolution", selection: $maxHeight) {
                        Text("480p").tag(480)
                        Text("720p").tag(720)
                        Text("1080p").tag(1080)
                        Text("Source").tag(2160)
                    }
                    .frame(maxWidth: 165)

                    if preset == .animatedGIF {
                        Picker("GIF FPS", selection: $gifFPS) {
                            Text("12 fps").tag(12)
                            Text("15 fps").tag(15)
                            Text("24 fps").tag(24)
                        }
                        .frame(maxWidth: 150)
                    }
                }

                Toggle("Burn-in active / bilingual subtitles", isOn: $burnSubtitles)
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.85))
            } else {
                Text("Keyframe-aligned AVPacket copy without re-encoding video.")
                    .font(.system(size: 11))
                    .foregroundStyle(.white.opacity(0.62))
            }

            if let pct = session.clipExportProgress {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: pct, total: 1.0)
                    Text("Exporting… \(Int((pct * 100).rounded()))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.75))
                }
            } else if let err = session.clipExportError {
                Text(err)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.red.opacity(0.9))
            } else if let outURL = session.lastExportedClipURL {
                HStack {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(outURL.lastPathComponent)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([outURL])
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.small)
                }
            }

            HStack {
                Spacer()
                if session.clipExportProgress != nil {
                    Button("Cancel Export") {
                        session.cancelABClipExport()
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                } else {
                    Button("Close", action: onClose)
                        .buttonStyle(MetalActionButtonStyle(prominent: false))
                    Button("Export Clip") {
                        session.setABLoopRange(start: customStart, end: customEnd)
                        session.startABClipExport(
                            preset: preset,
                            maxHeight: maxHeight,
                            gifFPS: gifFPS,
                            burnInSubtitles: burnSubtitles
                        )
                    }
                    .buttonStyle(MetalActionButtonStyle(prominent: true))
                }
            }
        }
        .foregroundStyle(.white)
        .padding(18)
        .frame(width: 440)
        .brushedMetalSurface(.panel, cornerRadius: 18, translucent: true)
        .onAppear {
            customStart = session.loopStart ?? max(0, session.currentTime - 5)
            customEnd = session.loopEnd ?? min(max(customStart + 5, session.duration), customStart + 15)
        }
    }

    private func timeAdjustBox(title: String, time: TimeInterval, onAdjust: @escaping (TimeInterval) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10))
                .foregroundStyle(.white.opacity(0.58))
            HStack(spacing: 4) {
                Button("-1s") { onAdjust(-1) }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.mini)
                Text(formatTime(time))
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .frame(width: 58, alignment: .center)
                Button("+1s") { onAdjust(1) }
                    .buttonStyle(MetalActionButtonStyle(prominent: false))
                    .controlSize(.mini)
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%02d:%02d", m, s)
    }
}
