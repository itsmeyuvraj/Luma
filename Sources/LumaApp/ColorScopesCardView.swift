import LumaCore
import SwiftUI

struct ColorScopesCardView: View {
    @Bindable var session: MediaSession

    var body: some View {
        let scopes = session.colorScopes
        let bitrateHistory = session.stats.bitrateHistoryMbps

        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("COLOR & BRIGHTNESS")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.75))
                Spacer()
                if let dovi = session.stats.doviProfileLabel {
                    Text(dovi)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.24)))
                        .foregroundStyle(Color.accentColor)
                }
                if session.stats.bitrateMbps > 0.01 {
                    Text(String(format: "%.1f Mbps", session.stats.bitrateMbps))
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                }
            }

            HStack(spacing: 10) {
                // Luma Waveform
                VStack(alignment: .leading, spacing: 3) {
                    Text("BRIGHTNESS LEVELS")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    Canvas { ctx, size in
                        drawScopePlane(
                            ctx: &ctx,
                            size: size,
                            cols: scopes.columns,
                            rows: scopes.rows,
                            bins: scopes.lumaWaveform,
                            color: Color(white: 0.92),
                            xOffset: 0,
                            xScale: 1
                        )
                    }
                    .frame(width: 156, height: 76)
                    .background(Color.black.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }

                // RGB Parade
                VStack(alignment: .leading, spacing: 3) {
                    Text("COLOR BALANCE")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    Canvas { ctx, size in
                        drawScopePlane(ctx: &ctx, size: size, cols: scopes.columns, rows: scopes.rows, bins: scopes.redParade, color: .red, xOffset: 0, xScale: 1.0 / 3.0)
                        drawScopePlane(ctx: &ctx, size: size, cols: scopes.columns, rows: scopes.rows, bins: scopes.greenParade, color: .green, xOffset: size.width / 3.0, xScale: 1.0 / 3.0)
                        drawScopePlane(ctx: &ctx, size: size, cols: scopes.columns, rows: scopes.rows, bins: scopes.blueParade, color: .blue, xOffset: (size.width * 2.0) / 3.0, xScale: 1.0 / 3.0)
                    }
                    .frame(width: 156, height: 76)
                    .background(Color.black.opacity(0.65))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }

            if bitrateHistory.count >= 2 {
                VStack(alignment: .leading, spacing: 2) {
                    Text("VIDEO DATA RATE")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.55))
                    Canvas { ctx, size in
                        let maxVal = max(1.0, bitrateHistory.max() ?? 1.0)
                        var path = Path()
                        for (idx, val) in bitrateHistory.enumerated() {
                            let x = size.width * CGFloat(idx) / CGFloat(max(1, bitrateHistory.count - 1))
                            let y = size.height * (1.0 - CGFloat(val / maxVal))
                            if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                            else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                        ctx.stroke(path, with: .color(.accentColor.opacity(0.92)), lineWidth: 1.5)
                    }
                    .frame(height: 22)
                    .background(Color.black.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                }
            }
        }
        .padding(12)
        .frostedSurface(.panel, cornerRadius: 12, translucent: true)
    }

    private func drawScopePlane(
        ctx: inout GraphicsContext,
        size: CGSize,
        cols: Int,
        rows: Int,
        bins: [UInt8],
        color: Color,
        xOffset: CGFloat,
        xScale: CGFloat
    ) {
        guard cols > 0, rows > 0, bins.count >= cols * rows else { return }
        let cw = (size.width * xScale) / CGFloat(cols)
        let rh = size.height / CGFloat(rows)
        for r in 0..<rows {
            for c in 0..<cols {
                let v = bins[r * cols + c]
                guard v > 0 else { continue }
                let alpha = min(1.0, Double(v) / 255.0)
                let rect = CGRect(x: xOffset + CGFloat(c) * cw, y: CGFloat(r) * rh, width: max(1.0, cw), height: max(1.0, rh))
                ctx.fill(Path(rect), with: .color(color.opacity(alpha)))
            }
        }
    }
}
