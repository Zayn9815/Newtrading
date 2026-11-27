import SwiftUI
import QXSignalEngine

/// Compact Top-Docked Dark Obsidian Signal Bar (sits ABOVE the resized Quotex WKWebView — 0% overlap):
/// (1) Collapsed Strip (38pt), (2) Full Signal Strip (~88pt) with clear BUY ↑ / SELL ↓ direction,
/// Trade Confirmation %, Expiry, Payout/EV, and exact Strategy/Concept readout; Tap -> SignalDetailSheet.
public struct SignalHUDView: View {
    @Bindable var browserStore: QuotexBrowserStore
    let palette: QXPalette
    @Binding var isCollapsed: Bool
    let onGenerateSignal: () -> Void
    let onOpenDetail: () -> Void
    let onOpenPairSelector: () -> Void
    let onOpenDiagnostics: () -> Void
    let onHapticTick: (TimeInterval, Bool) -> Void

    // Always-dark high-contrast terminal palette matching Quotex's dark chart UI
    private let barBackground = Color(qxHex: 0x0F131B)
    private let barElevated = Color(qxHex: 0x1A2130)
    private let inkPrimary = Color(qxHex: 0xF8FAFC)
    private let inkSecondary = Color(qxHex: 0x94A3B8)
    private let inkMuted = Color(qxHex: 0x64748B)
    private let buyGreen = Color(qxHex: 0x10B981)
    private let sellRed = Color(qxHex: 0xEF4444)
    private let goldAccent = Color(qxHex: 0xDEB853)
    private let warnAmber = Color(qxHex: 0xF59E0B)

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let evalTime = browserStore.aggregator.clockSync.peekEvalServerTime(at: MonotonicClock.nowNanoseconds())
            let secInMinute = evalTime > 0 ? Int(floor(evalTime)) % 60 : -1
            let countdownSec = secInMinute >= 0 ? (60 - secInMinute) % 60 : 0
            let phaseBanner = entryBannerState(secInMinute: secInMinute, countdown: countdownSec)

            VStack(spacing: 0) {
                if isCollapsed {
                    collapsedStrip(phaseBanner: phaseBanner)
                } else {
                    expandedSignalStrip(phaseBanner: phaseBanner)
                }

                // Compact 1-line inline warning ONLY for active late-spike abort or repeated WebContent crash
                if let abortReason = browserStore.preOpenAbortReason {
                    compactInlineNotice(
                        icon: "exclamationmark.triangle.fill",
                        text: "ABORT — Late Spike (\(abortReason))",
                        color: sellRed,
                        action: nil
                    )
                } else if browserStore.requiresManualReloadBanner {
                    compactInlineNotice(
                        icon: "arrow.clockwise.circle.fill",
                        text: "WebView restarted — Tap to Reload Chart",
                        color: warnAmber,
                        action: { browserStore.reloadChart() }
                    )
                }
            }
            .background(barBackground)
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(hudBottomAccentColor)
                    .frame(height: 1)
            }
            .onChange(of: secInMinute) { _, _ in
                let healthy = isFeedAndClockHealthy
                onHapticTick(evalTime, healthy)
            }
        }
    }

    // MARK: - State 1: Collapsed Strip (38pt)

    private func collapsedStrip(phaseBanner: (text: String, color: Color)) -> some View {
        HStack(spacing: 8) {
            Button(action: onOpenPairSelector) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(browserStore.activeSymbol.displayName)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(inkPrimary)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            if let trace = browserStore.currentDecisionTrace {
                Button(action: onOpenDetail) {
                    HStack(spacing: 6) {
                        actionPill(for: trace.verdict)
                        Text(String(format: "%.0f%%", trace.calibratedPWin * 100.0))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(inkPrimary)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Text(phaseBanner.text)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(phaseBanner.color)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            if hasDiagnosticAlert {
                diagnosticChip
            }

            Button(action: onGenerateSignal) {
                if browserStore.isGeneratingSignal {
                    ProgressView().tint(goldAccent).scaleEffect(0.7)
                } else {
                    Image(systemName: "bolt.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(goldAccent)
                        .frame(width: 24, height: 24)
                        .background(goldAccent.opacity(0.14), in: Circle())
                }
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.16)) { isCollapsed = false }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(inkSecondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 38)
    }

    // MARK: - State 2: Compact Docked Signal Strip

    private func expandedSignalStrip(phaseBanner: (text: String, color: Color)) -> some View {
        let trace = browserStore.currentDecisionTrace
        let payout = browserStore.activePayoutResolution
        let expiryMismatch: Bool = {
            guard let t = trace, let qExp = browserStore.quotexExpirySeconds else { return false }
            return qExp != t.recommendedExpirySeconds
        }()

        return VStack(alignment: .leading, spacing: 5) {
            // Row 1: Pair + Mode + Honest Phase Pill + Subtle Diag Chip (if needed) + Scan + Collapse
            HStack(spacing: 6) {
                Button(action: onOpenPairSelector) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        Text(browserStore.activeSymbol.displayName)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(inkPrimary)
                            .lineLimit(1)
                        Text(browserStore.activeSymbol.mode.rawValue)
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(browserStore.activeSymbol.isOTC ? goldAccent : buyGreen)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1.5)
                            .background(barElevated, in: Capsule())
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                if hasDiagnosticAlert {
                    diagnosticChip
                }

                Text(phaseBanner.text)
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(phaseBanner.color)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(phaseBanner.color.opacity(0.16), in: Capsule())
                    .lineLimit(1)

                Button(action: onGenerateSignal) {
                    if browserStore.isGeneratingSignal {
                        ProgressView().tint(goldAccent).scaleEffect(0.65)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "bolt.circle.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(goldAccent)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeInOut(duration: 0.16)) { isCollapsed = true }
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(inkSecondary)
                        .frame(width: 22, height: 22)
                        .background(barElevated, in: Circle())
                }
                .buttonStyle(.plain)
            }

            // Row 2: Unmistakable BUY ↑ / SELL ↓ Signal + Trade Confirmation % + Expiry + Payout/EV
            Button(action: onOpenDetail) {
                HStack(spacing: 8) {
                    if let trace {
                        actionPill(for: trace.verdict)

                        HStack(spacing: 3) {
                            Text("Conf")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(inkSecondary)
                            Text(String(format: "%.0f%%", trace.calibratedPWin * 100.0))
                                .font(.caption.weight(.heavy).monospacedDigit())
                                .foregroundStyle(confirmationColor(for: trace))
                        }

                        Text(QXFormatters.expiryLabel(trace.recommendedExpirySeconds))
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(inkPrimary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(barElevated, in: Capsule())

                        if expiryMismatch, let qExp = browserStore.quotexExpirySeconds {
                            Text("QX:\(QXFormatters.expiryLabel(qExp))")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(warnAmber)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 2)
                                .background(warnAmber.opacity(0.18), in: Capsule())
                        }

                        Spacer(minLength: 2)

                        Text(String(format: "%d%% · EV%+.2f", Int((trace.payoutRate * 100).rounded()), trace.expectedValue))
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(trace.expectedValue >= 0.02 ? buyGreen : inkSecondary)
                            .lineLimit(1)
                    } else {
                        Text("NO SIGNAL")
                            .font(.system(size: 10, weight: .heavy))
                            .foregroundStyle(inkSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(barElevated, in: Capsule())

                        let warmupText = browserStore.activeSnapshot?.warmupTier.label ?? "Connecting to live feed…"
                        Text(warmupText)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(inkSecondary)
                            .lineLimit(1)

                        Spacer(minLength: 4)

                        Text("\(payout.percentInt)% Payout")
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(inkPrimary)
                    }
                }
            }
            .buttonStyle(.plain)

            // Row 3: Strategy / Concept Breakdown directly visible (no need to guess why a signal fired)
            Button(action: onOpenDetail) {
                HStack(spacing: 5) {
                    if let trace {
                        Text(strategySummaryLine(for: trace))
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(trace.verdict.direction != nil ? inkPrimary.opacity(0.92) : inkSecondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 4)

                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(inkMuted)
                    } else {
                        Text("Tap ⚡ to scan now or wait for :00 candle close")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(inkMuted)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.top, 6)
        .padding(.bottom, 7)
    }

    // MARK: - Subviews & Formatters

    private func actionPill(for verdict: SignalVerdict) -> some View {
        let (title, bg): (String, Color) = {
            switch verdict {
            case .strong(.call): return ("BUY ↑", buyGreen)
            case .strong(.put): return ("SELL ↓", sellRed)
            case .weak(.call, _): return ("WEAK BUY ↑", warnAmber)
            case .weak(.put, _): return ("WEAK SELL ↓", warnAmber)
            case .noTrade: return ("NO TRADE", Color(qxHex: 0x334155))
            }
        }()

        return Text(title)
            .font(.caption.weight(.heavy))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .padding(.vertical, 3)
            .background(bg, in: Capsule())
            .lineLimit(1)
    }

    private func strategySummaryLine(for trace: SignalDecisionTrace) -> String {
        if let dir = trace.verdict.direction {
            let alignedNames = trace.voterResults
                .filter { $0.isAvailable && $0.vote == dir }
                .map { shortConceptName($0.displayName) }
            let countTag = "(\(trace.alignedCount)/\(trace.applicableEnabledCount))"
            if !alignedNames.isEmpty {
                return "Concept: \(alignedNames.prefix(3).joined(separator: " · ")) \(countTag)"
            }
            return "Aligned \(trace.alignedCount)/\(trace.applicableEnabledCount) strategies"
        }

        if let firstVeto = trace.hardVetoes.first {
            return "Blocked: \(firstVeto)"
        }
        if case .noTrade(let reasons) = trace.verdict, let first = reasons.first {
            return "Wait: \(first)"
        }
        return "Aligned \(trace.alignedCount)/\(trace.applicableEnabledCount) — waiting for confluence"
    }

    private func shortConceptName(_ fullName: String) -> String {
        // Trim verbose parenthetical suffixes for compact 1-line display
        if let parenIdx = fullName.firstIndex(of: "(") {
            return fullName[..<parenIdx].trimmingCharacters(in: .whitespaces)
        }
        return fullName
    }

    private var hasDiagnosticAlert: Bool {
        browserStore.schemaDriftDetected || browserStore.showLowerTimeframeBanner || browserStore.showZeroTrafficWarning
    }

    private var diagnosticChip: some View {
        Button(action: onOpenDiagnostics) {
            HStack(spacing: 3) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 9, weight: .bold))
                Text(browserStore.showLowerTimeframeBanner ? "Use 1m" : "Diag")
                    .font(.system(size: 9, weight: .bold))
            }
            .foregroundStyle(warnAmber)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(warnAmber.opacity(0.16), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private func compactInlineNotice(icon: String, text: String, color: Color, action: (() -> Void)?) -> some View {
        let content = HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .bold))
            Text(text)
                .font(.system(size: 10, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(color.opacity(0.88))

        return Group {
            if let action {
                Button(action: action) { content }.buttonStyle(.plain)
            } else {
                content
            }
        }
    }

    // MARK: - Alert State Helpers

    private var isFeedAndClockHealthy: Bool {
        guard let snap = browserStore.activeSnapshot else { return false }
        if snap.clockSyncState != .locked { return false }
        if case .stale = snap.freshnessTier { return false }
        return true
    }

    private var statusDotColor: Color {
        guard let snap = browserStore.activeSnapshot else { return inkMuted }
        if snap.clockSyncState != .locked { return warnAmber }
        switch snap.freshnessTier {
        case .fresh: return buyGreen
        case .quietDelayed: return warnAmber
        case .stale: return sellRed
        }
    }

    private var hudBottomAccentColor: Color {
        if browserStore.preOpenAbortReason != nil { return sellRed.opacity(0.85) }
        guard let trace = browserStore.currentDecisionTrace else { return Color.white.opacity(0.10) }
        switch trace.verdict {
        case .strong(.call): return buyGreen.opacity(0.85)
        case .strong(.put): return sellRed.opacity(0.85)
        case .weak: return warnAmber.opacity(0.75)
        case .noTrade: return Color.white.opacity(0.10)
        }
    }

    private func confirmationColor(for trace: SignalDecisionTrace) -> Color {
        switch trace.verdict {
        case .strong(.call): return buyGreen
        case .strong(.put): return sellRed
        case .weak: return warnAmber
        case .noTrade: return inkSecondary
        }
    }

    private func entryBannerState(secInMinute: Int, countdown: Int) -> (String, Color) {
        guard let snap = browserStore.activeSnapshot else {
            return ("WAITING FEED", inkSecondary)
        }
        if snap.clockSyncState != .locked {
            return ("SYNCING", warnAmber)
        }
        if case .stale = snap.freshnessTier {
            return ("FEED STALE", sellRed)
        }

        // Only display ENTRY / PREPARE states when a real directional BUY/SELL signal exists!
        guard let trace = browserStore.currentDecisionTrace,
              let direction = trace.verdict.direction else {
            if case .warmingUp = snap.warmupTier {
                return ("WARMING UP", warnAmber)
            }
            return ("SCANNING", inkSecondary)
        }

        if secInMinute < 0 {
            return ("SYNCING", inkSecondary)
        }
        if secInMinute >= 45 && secInMinute <= 59 {
            return (String(format: "PREPARE 00:%02d", countdown), goldAccent)
        }
        if secInMinute >= 0 && secInMinute <= 5 {
            return ("ENTER NOW", direction == .call ? buyGreen : sellRed)
        }
        return (String(format: "NEXT 00:%02d", countdown), inkSecondary)
    }
}
