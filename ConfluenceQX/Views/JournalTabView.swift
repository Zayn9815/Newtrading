import SwiftUI
import SwiftData
import QXSignalEngine

/// Automated 3-Section Live Journal (Zero Demo Wallet):
/// Section 1: Live Performance & Calibration Summary
/// Section 2: Active & Unverified Trades (1-tap WIN/LOSS/TIE manual override lock)
/// Section 3: Graded Trade History & Strategy Breakdown
public struct JournalTabView: View {
    @Bindable var coordinator: JournalGraderCoordinator
    let palette: QXPalette

    @Query(sort: \JournalTradeRecord.loggedAt, order: .reverse)
    private var records: [JournalTradeRecord]

    @State private var tierFilter: TierFilter = .all
    @State private var modeFilter: ModeFilter = .all
    @State private var outcomeFilter: OutcomeFilter = .all

    private enum TierFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case strong = "Strong"
        case weak = "Weak"
        var id: String { rawValue }
    }

    private enum ModeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case live = "LIVE"
        case otc = "OTC"
        var id: String { rawValue }
    }

    private enum OutcomeFilter: String, CaseIterable, Identifiable {
        case all = "All"
        case win = "WIN"
        case loss = "LOSS"
        case tie = "TIE"
        case aborted = "Aborted"
        var id: String { rawValue }
    }

    private var activeAndUnverified: [JournalTradeRecord] {
        records.filter {
            $0.outcome == .scheduledAwaitingOpen || $0.outcome == .activeInTrade || $0.outcome == .unverified
        }
    }

    private var gradedHistory: [JournalTradeRecord] {
        records.filter { rec in
            let isGradedOrAborted = (rec.outcome == .win || rec.outcome == .loss || rec.outcome == .tie || rec.outcome == .abortedPreOpen)
            guard isGradedOrAborted else { return false }

            switch tierFilter {
            case .all: break
            case .strong: if !rec.wasStrong { return false }
            case .weak: if rec.wasStrong { return false }
            }

            switch modeFilter {
            case .all: break
            case .live: if rec.mode != .live { return false }
            case .otc: if rec.mode != .otc { return false }
            }

            switch outcomeFilter {
            case .all:
                if rec.outcome == .abortedPreOpen { return false }
            case .win:
                if rec.outcome != .win { return false }
            case .loss:
                if rec.outcome != .loss { return false }
            case .tie:
                if rec.outcome != .tie { return false }
            case .aborted:
                if rec.outcome != .abortedPreOpen { return false }
            }
            return true
        }
    }

    public var body: some View {
        NavigationStack {
            List {
                if let banner = coordinator.persistenceBannerMessage {
                    Section {
                        Label(banner, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.warnAmber)
                    }
                }

                // SECTION 1: Live Performance & Calibration Summary
                Section("1 · Live Performance & Calibration") {
                    performanceSummaryCard
                }

                // SECTION 2: Active & Unverified Trades
                Section("2 · Active & Unverified Trades (\(activeAndUnverified.count))") {
                    if activeAndUnverified.isEmpty {
                        Text("No active or unverified signals. Eligible signals in :45–:59 or anchored :00–:05 log automatically.")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryInk)
                    } else {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            ForEach(activeAndUnverified, id: \.id) { rec in
                                activeTradeRow(rec, now: context.date)
                            }
                        }
                    }
                }

                // SECTION 3: Graded Trade History & Strategy Breakdown
                Section("3 · Graded History & Strategy Breakdown") {
                    filterControls

                    if !coordinator.performanceSummary.strategyBreakdown.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Per-Strategy Win Rate")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.secondaryInk)
                            ForEach(coordinator.performanceSummary.strategyBreakdown) { row in
                                HStack {
                                    Text(row.displayName)
                                        .font(.caption)
                                        .foregroundStyle(palette.primaryInk)
                                        .lineLimit(1)
                                    Spacer()
                                    Text("\(row.wins)W / \(row.losses)L")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.secondaryInk)
                                    Text(String(format: "%.0f%%", row.winRatePercent))
                                        .font(.caption.weight(.bold).monospacedDigit())
                                        .foregroundStyle(row.winRatePercent >= 55 ? palette.callGreen : palette.warnAmber)
                                        .frame(width: 42, alignment: .trailing)
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    if gradedHistory.isEmpty {
                        Text("No graded trades match the current filters yet.")
                            .font(.caption)
                            .foregroundStyle(palette.secondaryInk)
                    } else {
                        ForEach(gradedHistory, id: \.id) { rec in
                            gradedHistoryRow(rec)
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .safeAreaPadding(.bottom, 70)
            .navigationTitle("Live Journal")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                coordinator.recomputeMetricsAndCalibration()
            }
        }
    }

    // MARK: - Section 1 View

    private var performanceSummaryCard: some View {
        let sum = coordinator.performanceSummary
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Headline Win Rate")
                        .font(.caption)
                        .foregroundStyle(palette.secondaryInk)
                    Text(sum.decisiveCount > 0 ? String(format: "%.1f%%", sum.winRatePercent) : "—")
                        .font(.title2.weight(.heavy).monospacedDigit())
                        .foregroundStyle(sum.winRatePercent >= 55 ? palette.callGreen : palette.primaryInk)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(sum.wins)W · \(sum.losses)L · \(sum.ties)T")
                        .font(.subheadline.weight(.bold).monospacedDigit())
                        .foregroundStyle(palette.primaryInk)
                    Text("Excl. \(sum.unverifiedCount) Unv · \(sum.abortedPreOpenCount) Aborted")
                        .font(.caption2)
                        .foregroundStyle(palette.tertiaryInk)
                }
            }

            Divider()

            HStack(spacing: 12) {
                miniMetric("LIVE", sum.liveWins + sum.liveLosses > 0
                    ? String(format: "%.0f%% (%d/%d)", sum.liveWinRatePercent, sum.liveWins, sum.liveWins + sum.liveLosses)
                    : "0 trades")
                miniMetric("OTC", sum.otcWins + sum.otcLosses > 0
                    ? String(format: "%.0f%% (%d/%d)", sum.otcWinRatePercent, sum.otcWins, sum.otcWins + sum.otcLosses)
                    : "0 trades")
            }

            HStack(spacing: 12) {
                miniMetric("Brier Score", sum.brierScore.map { String(format: "%.3f", $0) } ?? "—")
                miniMetric("Realized EV", sum.meanRealizedEV.map { String(format: "%+.3f", $0) } ?? "—")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Stratified Platt Calibration Progress")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.secondaryInk)
                plattRow("LIVE", state: sum.livePlatt)
                plattRow("OTC", state: sum.otcPlatt)
            }
            .padding(8)
            .background(palette.elevated, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(.vertical, 4)
    }

    private func plattRow(_ title: String, state: PlattCalibrationState) -> some View {
        HStack {
            Text(title)
                .font(.caption2.weight(.bold))
                .foregroundStyle(palette.primaryInk)
                .frame(width: 38, alignment: .leading)
            Text("Decisive: \(state.totalDecisiveUsed)/30 · Strong: \(state.strongDecisiveUsed)/10")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(palette.secondaryInk)
            Spacer()
            Text(state.isCalibrated ? "LIVE FIT" : "PRIOR")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(state.isCalibrated ? palette.callGreen : palette.goldAccent)
        }
    }

    private func miniMetric(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(palette.tertiaryInk)
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(palette.primaryInk)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Section 2 Row (Active / Unverified + Manual Override)

    private func activeTradeRow(_ rec: JournalTradeRecord, now: Date) -> some View {
        let nowSec = Int64(now.timeIntervalSince1970)
        let remaining = max(0, rec.expiryEpochSeconds - nowSec)

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(rec.displayName)
                    .font(.subheadline.weight(.bold))
                Text(rec.direction.rawValue)
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.color(for: rec.direction), in: Capsule())
                Text(QXFormatters.expiryLabel(rec.expirySeconds))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.secondaryInk)
                Spacer()
                if rec.outcome == .unverified {
                    Text("UNVERIFIED")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(palette.warnAmber)
                } else {
                    Text("\(rec.outcome.rawValue) · \(remaining)s")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(palette.goldAccent)
                }
            }

            HStack {
                Text("Entry: \(QXFormatters.pipsToString(rec.entryPricePips, decimals: rec.quotedDecimals))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.secondaryInk)
                Spacer()
                Text(String(format: "P(Win) %.1f%% · EV %+.2f", rec.calibratedPWin * 100.0, rec.expectedValue))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.secondaryInk)
            }

            if rec.outcome == .unverified {
                HStack(spacing: 8) {
                    Text("Manual Grade:")
                        .font(.caption2)
                        .foregroundStyle(palette.tertiaryInk)
                    overrideButton("WIN", color: palette.callGreen) {
                        coordinator.applyManualOverride(recordId: rec.id, outcome: .win)
                    }
                    overrideButton("LOSS", color: palette.putRed) {
                        coordinator.applyManualOverride(recordId: rec.id, outcome: .loss)
                    }
                    overrideButton("TIE", color: palette.mutedSlate) {
                        coordinator.applyManualOverride(recordId: rec.id, outcome: .tie)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
    }

    private func overrideButton(_ label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(color, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Section 3 Filters & Graded History Row

    private var filterControls: some View {
        VStack(spacing: 8) {
            Picker("Tier", selection: $tierFilter) {
                ForEach(TierFilter.allCases) { t in Text(t.rawValue).tag(t) }
            }
            .pickerStyle(.segmented)

            HStack(spacing: 8) {
                Picker("Mode", selection: $modeFilter) {
                    ForEach(ModeFilter.allCases) { m in Text(m.rawValue).tag(m) }
                }
                .pickerStyle(.segmented)

                Picker("Outcome", selection: $outcomeFilter) {
                    ForEach(OutcomeFilter.allCases) { o in Text(o.rawValue).tag(o) }
                }
                .pickerStyle(.menu)
            }
        }
        .padding(.vertical, 4)
    }

    private func gradedHistoryRow(_ rec: JournalTradeRecord) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(rec.displayName)
                    .font(.subheadline.weight(.semibold))
                Text(rec.direction.rawValue)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.color(for: rec.direction))
                Text(rec.wasStrong ? "STRONG" : "WEAK")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(rec.wasStrong ? palette.goldAccent : palette.secondaryInk)
                Spacer()
                Text(rec.outcome.rawValue)
                    .font(.caption.weight(.heavy))
                    .foregroundStyle(outcomeColor(rec.outcome))
            }

            HStack {
                Text("\(QXFormatters.pipsToString(rec.entryPricePips, decimals: rec.quotedDecimals)) → \(QXFormatters.pipsToString(rec.exitPricePips, decimals: rec.quotedDecimals))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.secondaryInk)
                Spacer()
                Text(rec.gradingSource.rawValue)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(palette.tertiaryInk)
            }

            if !rec.abortReason.isEmpty {
                Text(rec.abortReason)
                    .font(.caption2)
                    .foregroundStyle(palette.warnAmber)
            }
        }
        .padding(.vertical, 2)
    }

    private func outcomeColor(_ outcome: JournalOutcomeKind) -> Color {
        switch outcome {
        case .win: return palette.callGreen
        case .loss: return palette.putRed
        case .tie: return palette.mutedSlate
        case .abortedPreOpen: return palette.warnAmber
        default: return palette.secondaryInk
        }
    }
}
