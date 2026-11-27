import SwiftUI
import QXSignalEngine

/// 3-State Floating Liquid Glass HUD (top-docked below safe area):
/// (1) Collapsed Pill (<= 48pt), (2) Compact Signal Strip (<= 108pt), (3) Tap -> SignalDetailSheet.
public struct SignalHUDView: View {
    @Bindable var browserStore: QuotexBrowserStore
    let palette: QXPalette
    @Binding var isCollapsed: Bool
    let onGenerateSignal: () -> Void
    let onOpenDetail: () -> Void
    let onOpenPairSelector: () -> Void
    let onOpenDiagnostics: () -> Void
    let onHapticTick: (TimeInterval, Bool) -> Void

    public var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let evalTime = browserStore.aggregator.clockSync.peekEvalServerTime(at: MonotonicClock.nowNanoseconds())
            let secInMinute = evalTime > 0 ? Int(floor(evalTime)) % 60 : -1
            let countdownSec = secInMinute >= 0 ? (60 - secInMinute) % 60 : 0
            let phaseBanner = entryBannerState(secInMinute: secInMinute, countdown: countdownSec)

            VStack(spacing: 6) {
                if isCollapsed {
                    collapsedPill(phaseBanner: phaseBanner, countdown: countdownSec)
                } else {
                    compactSignalStrip(phaseBanner: phaseBanner)
                }

                // Inline alert strips (non-blocking, top-docked, well above 140pt bottom clearance)
                alertBanners
            }
            .onChange(of: secInMinute) { _, _ in
                let healthy = isFeedAndClockHealthy
                onHapticTick(evalTime, healthy)
            }
        }
    }

    // MARK: - State 1: Collapsed Pill (<= 48pt)

    private func collapsedPill(phaseBanner: (text: String, color: Color), countdown: Int) -> some View {
        HStack(spacing: 8) {
            Button(action: onOpenPairSelector) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                    Text(browserStore.activeSymbol.displayName)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.primaryInk)
                        .lineLimit(1)
                }
            }
            .buttonStyle(.plain)

            if let trace = browserStore.currentDecisionTrace {
                Text(trace.verdict.label)
                    .font(.caption2.weight(.heavy))
                    .foregroundStyle(palette.color(for: trace.verdict))
                    .lineLimit(1)
            } else {
                Text(phaseBanner.text)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(phaseBanner.color)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(action: onGenerateSignal) {
                if browserStore.isGeneratingSignal {
                    ProgressView().scaleEffect(0.7)
                } else {
                    Image(systemName: "bolt.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(palette.goldAccent)
                }
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.easeInOut(duration: 0.18)) { isCollapsed = false }
            } label: {
                Image(systemName: "chevron.down.circle.fill")
                    .font(.subheadline)
                    .foregroundStyle(palette.secondaryInk)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .frame(height: 44) // strictly <= 48pt
        .qxLiquidGlass(cornerRadius: 22, accentBorder: hudAccentBorder)
    }

    // MARK: - State 2: Compact Signal Strip (<= 108pt)

    private func compactSignalStrip(phaseBanner: (text: String, color: Color)) -> some View {
        let trace = browserStore.currentDecisionTrace
        let payout = browserStore.activePayoutResolution
        let expiryMismatch: Bool = {
            guard let t = trace, let qExp = browserStore.quotexExpirySeconds else { return false }
            return qExp != t.recommendedExpirySeconds
        }()

        return VStack(alignment: .leading, spacing: 6) {
            // Row 1: Pair + Mode + Entry Phase Banner + Collapse/Scan
            HStack(spacing: 6) {
                Button(action: onOpenPairSelector) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 7, height: 7)
                        Text(browserStore.activeSymbol.displayName)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(palette.primaryInk)
                            .lineLimit(1)
                        Text(browserStore.activeSymbol.mode.rawValue)
                            .font(.system(size: 9, weight: .heavy))
                            .foregroundStyle(browserStore.activeSymbol.isOTC ? palette.goldAccent : palette.callGreen)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.08), in: Capsule())
                    }
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                Text(phaseBanner.text)
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(phaseBanner.color)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(phaseBanner.color.opacity(0.16), in: Capsule())
                    .lineLimit(1)

                Button(action: onGenerateSignal) {
                    if browserStore.isGeneratingSignal {
                        ProgressView().scaleEffect(0.65)
                            .frame(width: 24, height: 24)
                    } else {
                        Image(systemName: "bolt.circle.fill")
                            .font(.title3)
                            .foregroundStyle(palette.goldAccent)
                    }
                }
                .buttonStyle(.plain)

                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { isCollapsed = true }
                } label: {
                    Image(systemName: "chevron.up.circle.fill")
                        .font(.subheadline)
                        .foregroundStyle(palette.secondaryInk)
                }
                .buttonStyle(.plain)
            }

            // Row 2: Verdict, Expiry (+ mismatch), Strength %, Payout/EV, Tap -> Detail Sheet
            Button(action: onOpenDetail) {
                HStack(spacing: 8) {
                    if let trace {
                        Text(trace.verdict.label)
                            .font(.caption.weight(.heavy))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.color(for: trace.verdict), in: Capsule())

                        HStack(spacing: 3) {
                            Text(QXFormatters.expiryLabel(trace.recommendedExpirySeconds))
                                .font(.caption.weight(.bold).monospacedDigit())
                                .foregroundStyle(palette.primaryInk)
                            if expiryMismatch, let qExp = browserStore.quotexExpirySeconds {
                                Text("QX:\(QXFormatters.expiryLabel(qExp))")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(palette.warnAmber)
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 1)
                                    .background(palette.warnAmber.opacity(0.20), in: Capsule())
                            }
                        }

                        Text(String(format: "%.0f%%", trace.calibratedPWin * 100.0))
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(palette.primaryInk)

                        Text(String(format: "%d%% · EV%+.2f", Int((trace.payoutRate * 100).rounded()), trace.expectedValue))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(trace.expectedValue >= 0.02 ? palette.callGreen : palette.secondaryInk)
                            .lineLimit(1)
                    } else {
                        let warmupText = browserStore.activeSnapshot?.warmupTier.label ?? "Listening for Quotex stream…"
                        Text(warmupText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.secondaryInk)
                            .lineLimit(1)
                        Spacer()
                        Text("\(payout.percentInt)% \(payout.source.rawValue)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(palette.primaryInk)
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)

            // Row 3: Summary (e.g. "4/6 Aligned") + max 2 context pills
            HStack(spacing: 6) {
                if let trace {
                    Text("\(trace.alignedCount)/\(trace.applicableEnabledCount) Aligned")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(palette.secondaryInk)

                    ForEach(Array(trace.contextBadges.prefix(2)), id: \.self) { pill in
                        Text(pill)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.primaryInk)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.white.opacity(0.10), in: Capsule())
                            .lineLimit(1)
                    }
                } else {
                    Text("Tap ⚡ to evaluate or wait for :00 bar lock")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.tertiaryInk)
                }
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxHeight: 106) // strictly <= 108pt
        .qxLiquidGlass(cornerRadius: 16, accentBorder: hudAccentBorder)
    }

    // MARK: - Split Alert Banners

    @ViewBuilder
    private var alertBanners: some View {
        if let abortReason = browserStore.preOpenAbortReason {
            bannerStrip(
                icon: "exclamationmark.triangle.fill",
                text: "ABORT — Late Spike Detected (\(abortReason))",
                color: palette.putRed
            )
        } else if browserStore.requiresManualReloadBanner {
            Button(action: { browserStore.reloadChart() }) {
                bannerStrip(
                    icon: "arrow.clockwise.circle.fill",
                    text: "WebContent restarted repeatedly — Tap to Reload Chart",
                    color: palette.putRed
                )
            }
            .buttonStyle(.plain)
        } else if browserStore.schemaDriftDetected {
            Button(action: onOpenDiagnostics) {
                bannerStrip(
                    icon: "waveform.badge.exclamationmark",
                    text: "SCHEMA DRIFT DETECTED — Tap for Diagnostics",
                    color: palette.putRed
                )
            }
            .buttonStyle(.plain)
        } else if browserStore.showLowerTimeframeBanner {
            bannerStrip(
                icon: "clock.badge.exclamationmark",
                text: "Switch Quotex chart timeframe to 1m or lower for warmup",
                color: palette.warnAmber
            )
        } else if browserStore.showZeroTrafficWarning {
            Button(action: onOpenDiagnostics) {
                bannerStrip(
                    icon: "antenna.radiowaves.left.and.right.slash",
                    text: "Zero WS Traffic (>10s) — Check feed or Reload",
                    color: palette.warnAmber
                )
            }
            .buttonStyle(.plain)
        }
    }

    private func bannerStrip(icon: String, text: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2.weight(.bold))
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(color.opacity(0.92), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // MARK: - Alert State Helpers

    private var isFeedAndClockHealthy: Bool {
        guard let snap = browserStore.activeSnapshot else { return false }
        if snap.clockSyncState != .locked { return false }
        if case .stale = snap.freshnessTier { return false }
        return true // .fresh and .quietDelayed keep READY + haptics active
    }

    private var statusDotColor: Color {
        guard let snap = browserStore.activeSnapshot else { return palette.mutedSlate }
        if snap.clockSyncState != .locked { return palette.putRed }
        switch snap.freshnessTier {
        case .fresh: return palette.callGreen
        case .quietDelayed: return palette.warnAmber
        case .stale: return palette.putRed
        }
    }

    private var hudAccentBorder: Color? {
        if browserStore.preOpenAbortReason != nil { return palette.putRed.opacity(0.85) }
        guard let trace = browserStore.currentDecisionTrace else { return nil }
        switch trace.verdict {
        case .strong(let dir): return palette.color(for: dir).opacity(0.75)
        case .weak: return palette.warnAmber.opacity(0.65)
        case .noTrade: return nil
        }
    }

    private func entryBannerState(secInMinute: Int, countdown: Int) -> (String, Color) {
        if let snap = browserStore.activeSnapshot {
            if snap.clockSyncState != .locked {
                return ("CLOCK UNSYNCED", palette.putRed)
            }
            if case .stale = snap.freshnessTier {
                return ("TRANSPORT STALE", palette.putRed)
            }
        }
        if secInMinute < 0 {
            return ("SYNCING", palette.mutedSlate)
        }
        if secInMinute >= 45 && secInMinute <= 59 {
            return (String(format: "READY (00:%02d)", countdown), palette.goldAccent)
        }
        if secInMinute >= 0 && secInMinute <= 5 {
            return ("ENTRY ACTIVE", palette.callGreen)
        }
        return ("LATE ENTRY · Preview", palette.mutedSlate)
    }
}
