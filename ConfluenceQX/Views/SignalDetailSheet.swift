import SwiftUI
import QXSignalEngine

/// Expanded Signal Detail Drawer (presented as .sheet with .medium / .large detents).
public struct SignalDetailSheet: View {
    let trace: SignalDecisionTrace
    let palette: QXPalette
    @Environment(\.dismiss) private var dismiss

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    verdictHeaderCard
                    quantMetricsGrid
                    mtfBiasSection
                    if !trace.hardVetoes.isEmpty {
                        vetoSection
                    }
                    if !trace.softPenalties.isEmpty {
                        softPenaltySection
                    }
                    votersSection
                    if !trace.contextBadges.isEmpty {
                        contextBadgesSection
                    }
                }
                .padding(16)
            }
            .background(palette.canvas.ignoresSafeArea())
            .navigationTitle("Signal Breakdown")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .fontWeight(.semibold)
                }
            }
        }
    }

    private var verdictHeaderCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(trace.displayName)
                        .font(.headline.weight(.bold))
                        .foregroundStyle(palette.primaryInk)
                    Text("\(trace.mode.rawValue) · \(trace.warmupTier.label)")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryInk)
                }
                Spacer()
                Text(verdictDisplayLabel(trace.verdict))
                    .font(.subheadline.weight(.heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.color(for: trace.verdict), in: Capsule())
            }

            if case .weak(_, let reasons) = trace.verdict, !reasons.isEmpty {
                Text("Downgraded: " + reasons.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(palette.warnAmber)
            }

            HStack(spacing: 12) {
                metricPill("Expiry", QXFormatters.expiryLabel(trace.recommendedExpirySeconds))
                metricPill("Win Prob", String(format: "%.1f%%", trace.calibratedPWin * 100.0))
                metricPill("Payout", "\(Int((trace.payoutRate * 100).rounded()))% (\(trace.payoutSource.rawValue))")
                metricPill("EV", String(format: "%+.3f", trace.expectedValue))
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.border, lineWidth: 0.75)
        )
    }

    private var quantMetricsGrid: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Quant & Regime Telemetry")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryInk)

            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 8) {
                statBox("Raw Score", String(format: "%.2f", trace.rawScore))
                statBox("Aligned", "\(trace.alignedCount)/\(trace.applicableEnabledCount)")
                statBox("Agreement", String(format: "%.0f%%", trace.agreementRatio * 100.0))
                statBox("Hurst (H)", trace.hurst.map { String(format: "%.2f", $0) } ?? "—")
                statBox("CI (14)", trace.choppinessIndex14.map { String(format: "%.1f", $0) } ?? "—")
                statBox("ER (10)", trace.efficiencyRatio10.map { String(format: "%.2f", $0) } ?? "—")
            }

            if let btw = trace.barsToWall {
                Text(String(format: "Opposing S&R Wall Distance: %.2f ATR-bars", btw))
                    .font(.caption)
                    .foregroundStyle(btw < 0.5 ? palette.putRed : palette.secondaryInk)
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var mtfBiasSection: some View {
        HStack(spacing: 10) {
            Text("MTF Alignment")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryInk)
            Spacer()
            biasChip("1M", trace.bias1M)
            biasChip("5M", trace.bias5M)
            biasChip("10M", trace.bias10M)
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var vetoSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Hard Vetoes")
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.putRed)
            ForEach(trace.hardVetoes, id: \.self) { veto in
                Label(veto, systemImage: "xmark.octagon.fill")
                    .font(.caption)
                    .foregroundStyle(palette.putRed)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.putRed.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var softPenaltySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Soft Penalties")
                .font(.caption.weight(.bold))
                .foregroundStyle(palette.warnAmber)
            ForEach(trace.softPenalties, id: \.name) { pen in
                HStack {
                    Text(pen.name)
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Text(String(format: "-%.2f", pen.amount))
                        .font(.caption.monospacedDigit())
                }
                .foregroundStyle(palette.warnAmber)
                Text(pen.detail)
                    .font(.caption2)
                    .foregroundStyle(palette.secondaryInk)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.warnAmber.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private var votersSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Strategy Voters (\(trace.voterResults.count))")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryInk)

            if trace.voterResults.isEmpty {
                Text("Short-circuited before voter evaluation.")
                    .font(.caption)
                    .foregroundStyle(palette.tertiaryInk)
            } else {
                ForEach(trace.voterResults) { voter in
                    HStack(alignment: .top, spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(voter.displayName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.primaryInk)
                            Text(voter.reason)
                                .font(.caption2)
                                .foregroundStyle(palette.secondaryInk)
                        }
                        Spacer()
                        Text(voterLabel(voter))
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(voterColor(voter))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(voterColor(voter).opacity(0.16), in: Capsule())
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private var contextBadgesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Context & Session Badges")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.secondaryInk)
            QXFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(trace.contextBadges, id: \.self) { badge in
                    Text(badge)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.primaryInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.elevated, in: Capsule())
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func metricPill(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(palette.tertiaryInk)
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(palette.primaryInk)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func statBox(_ title: String, _ value: String) -> some View {
        VStack(spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(palette.tertiaryInk)
            Text(value)
                .font(.subheadline.weight(.bold).monospacedDigit())
                .foregroundStyle(palette.primaryInk)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func biasChip(_ tf: String, _ bias: MTFBias) -> some View {
        let color = palette.color(for: bias.direction)
        return Text("\(tf): \(bias.rawValue)")
            .font(.caption2.weight(.bold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(color.opacity(0.16), in: Capsule())
    }

    private func verdictDisplayLabel(_ verdict: SignalVerdict) -> String {
        switch verdict {
        case .strong(.call): return "STRONG BUY ↑"
        case .strong(.put): return "STRONG SELL ↓"
        case .weak(.call, _): return "WEAK BUY ↑"
        case .weak(.put, _): return "WEAK SELL ↓"
        case .noTrade: return "NO TRADE"
        }
    }

    private func voterLabel(_ v: VoterResult) -> String {
        if !v.isAvailable { return "N/A" }
        switch v.vote {
        case .call: return "BUY ↑"
        case .put: return "SELL ↓"
        case .none: return "NEUTRAL"
        }
    }

    private func voterColor(_ v: VoterResult) -> Color {
        if !v.isAvailable { return palette.tertiaryInk }
        return palette.color(for: v.vote)
    }
}
