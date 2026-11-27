import Foundation

// MARK: - Pipeline Input Context

public struct PipelineEvaluationInput: Sendable {
    public let snapshot: MTFMarketSnapshot
    public let config: EngineConfigSnapshot
    public let payoutResolution: PayoutResolution
    public let plattState: PlattCalibrationState
    public let calendarShield: CalendarShieldStatus
    public let rssHeadlines: [RSSHeadline]
    public let rssUnverified: Bool
    public let spotLagSnapshot: SpotLagSnapshot?
    public let quotexExpirySeconds: Int?
    public let evaluatedAtWall: Date
    public let monotonicNowNs: UInt64
    public let enforceSpikeTimingWindow: Bool

    public init(
        snapshot: MTFMarketSnapshot,
        config: EngineConfigSnapshot,
        payoutResolution: PayoutResolution,
        plattState: PlattCalibrationState,
        calendarShield: CalendarShieldStatus = .clear,
        rssHeadlines: [RSSHeadline] = [],
        rssUnverified: Bool = false,
        spotLagSnapshot: SpotLagSnapshot? = nil,
        quotexExpirySeconds: Int? = nil,
        evaluatedAtWall: Date = Date(),
        monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds(),
        enforceSpikeTimingWindow: Bool = true
    ) {
        self.snapshot = snapshot
        self.config = config
        self.payoutResolution = payoutResolution
        self.plattState = plattState
        self.calendarShield = calendarShield
        self.rssHeadlines = rssHeadlines
        self.rssUnverified = rssUnverified
        self.spotLagSnapshot = spotLagSnapshot
        self.quotexExpirySeconds = quotexExpirySeconds
        self.evaluatedAtWall = evaluatedAtWall
        self.monotonicNowNs = monotonicNowNs
        self.enforceSpikeTimingWindow = enforceSpikeTimingWindow
    }
}

// MARK: - 8-Step Ordered Short-Circuiting Signal Pipeline

public enum SignalPipeline: Sendable {

    /// Executes the exact 8-step Confluence QX evaluation pipeline:
    /// 1. Stale Feed Gate
    /// 2. Market Closed Gate
    /// 3. Warmup Readiness Gate
    /// 4. Pre-Voter Direction-Agnostic Hard Vetoes (News, Spike, Regime/Anti-Chop)
    /// 5a. Alignment, Conflict & MTF Lock Gate
    /// 5b. Post-Voter Direction-Aware Hard Vetoes (OTC Streak Exhaustion, Opposing S&R Wall)
    /// 6. Normalized Unsigned Conviction Score s in [0, 1]
    /// 7. Overflow-Safe Platt Calibration
    /// 8. Quality & EV Payout Gate
    public static func evaluate(_ input: PipelineEvaluationInput) -> SignalDecisionTrace {
        let snap = input.snapshot
        let sym = snap.symbol
        let mode = sym.mode
        let cfg = input.config
        let payout = input.payoutResolution
        let hash = cfg.configSnapshotHash

        let bias1M = TechnicalIndicators.timeframeBias(bars: snap.bars1M, left: 2, right: 2)
        let bias5M = TechnicalIndicators.timeframeBias(bars: snap.bars5M, left: 3, right: 3)
        let bias10M = TechnicalIndicators.timeframeBias(bars: snap.bars10M, left: 2, right: 2)

        var badges: [String] = []
        if sym.isUnknownCalendarMapping && !sym.isOTC {
            badges.append("USD Calendar Fallback")
        }
        if input.rssUnverified && !sym.isOTC {
            badges.append("News Unverified")
        }
        if case .quietDelayed(let age) = snap.freshnessTier {
            badges.append(String(format: "Pair Quiet (%.0fs)", age))
        }
        if case .partial1M5M = snap.warmupTier {
            badges.append("10M Pending")
        }
        if payout.isEstimated {
            badges.append("\(payout.percentInt)% Est.")
        }

        let sessionReport = SessionQualityEvaluator.evaluate(at: input.evaluatedAtWall, symbol: sym)
        badges.append(sessionReport.badgeText)

        if let calBadge = input.calendarShield.badgeText, !sym.isOTC {
            badges.append(calBadge)
        }

        func makeNoTrade(
            reasons: [String],
            regime: RegimeMetrics? = nil,
            voters: [VoterResult] = [],
            softPenalties: [SoftPenalty] = [],
            aligned: Int = 0,
            opposing: Int = 0,
            applicable: Int = 0,
            agreement: Double = 0.0,
            direction: TradeDirection? = nil,
            barsToWall: Double? = nil,
            expirySec: Int = 60
        ) -> SignalDecisionTrace {
            SignalDecisionTrace(
                symbolId: sym.id,
                displayName: sym.displayName,
                mode: mode,
                evaluatedAtWall: input.evaluatedAtWall,
                evalServerTime: snap.evalServerTime,
                verdict: .noTrade(reasons: reasons),
                consensusDirection: direction,
                recommendedExpirySeconds: expirySec,
                quotexExpirySeconds: input.quotexExpirySeconds,
                rawScore: 0.0,
                calibratedPWin: input.plattState.predict(score: 0.0),
                payoutRate: payout.rate,
                payoutSource: payout.source,
                payoutIsEstimated: payout.isEstimated,
                expectedValue: QuantMath.expectedValue(pWin: input.plattState.predict(score: 0.0), payoutRate: payout.rate),
                alignedCount: aligned,
                opposingCount: opposing,
                applicableEnabledCount: applicable,
                agreementRatio: agreement,
                hurst: regime?.hurst,
                efficiencyRatio10: regime?.efficiencyRatio10,
                choppinessIndex14: regime?.choppinessIndex14,
                barsToWall: barsToWall,
                bias1M: bias1M,
                bias5M: bias5M,
                bias10M: bias10M,
                voterResults: voters,
                softPenalties: softPenalties,
                hardVetoes: reasons,
                contextBadges: badges,
                warmupTier: snap.warmupTier,
                freshnessTier: snap.freshnessTier,
                configSnapshotHash: hash
            )
        }

        // STEP 1: Stale Feed Gate
        if case .stale(let reason) = snap.freshnessTier {
            return makeNoTrade(reasons: ["NO TRADE — Stale Feed (\(reason))"])
        }

        // STEP 2: Market Closed Gate
        if !payout.isOpen || payout.rate <= 0.0 {
            return makeNoTrade(reasons: ["NO TRADE — Market Closed"])
        }

        // STEP 3: Warmup Readiness Gate
        if snap.requiresLowerChartTimeframe {
            return makeNoTrade(reasons: ["NO TRADE — Switch Quotex chart to 1m or lower"])
        }
        switch snap.warmupTier {
        case .warmingUp(let bars1m):
            return makeNoTrade(reasons: ["NO TRADE — Insufficient History (\(bars1m)/65 1M bars)"])
        case .partial1M5M(_, let bars10m):
            if cfg.isGateEnabled(.mtfAlignmentLock) {
                return makeNoTrade(reasons: ["NO TRADE — MTF Lock requires 15 complete 10M bars (\(bars10m)/15)"])
            }
        case .fullMTF:
            break
        }

        // STEP 4: Pre-Voter Direction-Agnostic Hard Vetoes
        var softPenalties: [SoftPenalty] = []

        // 4a. Economic Calendar Shield (LIVE only)
        if !sym.isOTC && cfg.isGateEnabled(.newsKillSwitch) {
            switch input.calendarShield {
            case .highHardVeto(let title, let mins):
                return makeNoTrade(reasons: ["NO TRADE — High-Impact News Kill-Switch (\(mins)m: \(title))"])
            case .highSoftWarning(let title, let mins):
                softPenalties.append(SoftPenalty(name: "News Warning", amount: 0.10, detail: "\(title) (\(mins)m)"))
            case .unverified(let reason):
                if cfg.failClosedCalendar {
                    return makeNoTrade(reasons: ["NO TRADE — Fail-Closed Calendar Unverified (\(reason))"])
                }
            case .clear, .mediumWarning, .bankHolidayWarning:
                break
            }
        }

        // 4b. Last-Second Spike Guard (SHARED — Both LIVE & OTC)
        if cfg.isGateEnabled(.lastSecondSpikeGuard) {
            let spikeOutcome = LastSecondSpikeGuard.evaluate(
                snapshot: snap,
                mode: mode,
                enforceTimingWindow: input.enforceSpikeTimingWindow
            )
            switch spikeOutcome {
            case .hardVeto(let detail):
                return makeNoTrade(reasons: ["NO TRADE — Last-Second Spike Guard (\(detail))"])
            case .softPenalty(let amt, let detail):
                softPenalties.append(SoftPenalty(name: "Spike Velocity", amount: amt, detail: detail))
            case .clear:
                break
            }
        }

        // 4c. Regime / Anti-Chop Filter (Hurst + Anis-Lloyd, CI_14, ER_10)
        let regime = QuantMath.evaluateRegime(bars1M: snap.bars1M)
        if cfg.isGateEnabled(.regimeAntiChop) && regime.isChoppyRandom {
            return makeNoTrade(
                reasons: [String(
                    format: "NO TRADE — Choppy / Random Regime (H=%.2f, CI=%.1f, ER=%.2f)",
                    locale: Locale(identifier: "en_US_POSIX"),
                    regime.hurst,
                    regime.choppinessIndex14,
                    regime.efficiencyRatio10
                )],
                regime: regime,
                softPenalties: softPenalties
            )
        }

        // Session Low-Liquidity soft penalty (Live FX/Metals/Indices only)
        if sessionReport.softPenaltyAmount > 0 {
            softPenalties.append(SoftPenalty(name: "Low-Liquidity Chop", amount: sessionReport.softPenaltyAmount, detail: sessionReport.badgeText))
        }

        // STEP 5a: Directional Voters, Alignment, Conflict & MTF Lock Gate
        let voters: [VoterResult]
        if sym.isOTC {
            voters = OTCStrategyVoters.evaluateAll(snapshot: snap, config: cfg)
        } else {
            voters = LiveStrategyVoters.evaluateAll(
                snapshot: snap,
                config: cfg,
                spotLagSnapshot: input.spotLagSnapshot,
                monotonicNowNs: input.monotonicNowNs
            )
        }

        let applicable = voters.filter(\.isAvailable)
        let callVoters = applicable.filter { $0.vote == .call }
        let putVoters = applicable.filter { $0.vote == .put }

        let callCount = callVoters.count
        let putCount = putVoters.count

        if callCount == putCount {
            return makeNoTrade(
                reasons: ["Split / No Consensus"],
                regime: regime,
                voters: voters,
                softPenalties: softPenalties,
                aligned: callCount,
                opposing: putCount,
                applicable: applicable.count
            )
        }

        let consensusDirection: TradeDirection = callCount > putCount ? .call : .put
        let alignedVoters = consensusDirection == .call ? callVoters : putVoters
        let opposingVoters = consensusDirection == .call ? putVoters : callVoters

        let alignedCount = alignedVoters.count
        let opposingCount = opposingVoters.count
        let totalVotes = alignedCount + opposingCount
        let agreement = totalVotes > 0 ? Double(alignedCount) / Double(totalVotes) : 0.0

        let sumAgreeWeight = alignedVoters.reduce(0.0) { $0 + $1.weight }
        let sumOpposeWeight = opposingVoters.reduce(0.0) { $0 + $1.weight }
        let sumApplicableWeight = max(applicable.reduce(0.0) { $0 + $1.weight }, 1e-9)

        let minAlign = cfg.minAlignment(for: sym)
        var step5aFailures: [String] = []
        if alignedCount < minAlign {
            step5aFailures.append("Alignment \(alignedCount)/\(minAlign) below minimum")
        }
        if opposingCount > 1 {
            step5aFailures.append("Conflict Guard: \(opposingCount) opposing voters (>1)")
        }
        if agreement < 0.70 {
            step5aFailures.append(String(format: "Conflict Guard: agreement %.1f%% < 70%%", agreement * 100.0))
        }
        if sumAgreeWeight <= sumOpposeWeight {
            step5aFailures.append("Agree weight <= oppose weight")
        }

        if cfg.isGateEnabled(.mtfAlignmentLock) {
            let targetBias: MTFBias = (consensusDirection == .call) ? .call : .put
            if bias1M != targetBias || bias5M != targetBias || bias10M != targetBias {
                step5aFailures.append("MTF Lock mismatch (1M:\(bias1M.rawValue) 5M:\(bias5M.rawValue) 10M:\(bias10M.rawValue))")
            }
        }

        if !step5aFailures.isEmpty {
            return makeNoTrade(
                reasons: step5aFailures,
                regime: regime,
                voters: voters,
                softPenalties: softPenalties,
                aligned: alignedCount,
                opposing: opposingCount,
                applicable: applicable.count,
                agreement: agreement,
                direction: consensusDirection
            )
        }

        // STEP 5b: Post-Voter Direction-Aware Hard Vetoes
        // 5b-1: OTC Streak Exhaustion Guard (ONLY when consensusDirection == streakDirection)
        if sym.isOTC && cfg.isGateEnabled(.streakExhaustionGuard) {
            let streakOutcome = StreakExhaustionGuard.evaluate(bars1M: snap.bars1M, consensusDirection: consensusDirection)
            switch streakOutcome {
            case .hardVeto(let detail):
                return makeNoTrade(
                    reasons: ["NO TRADE — \(detail)"],
                    regime: regime,
                    voters: voters,
                    softPenalties: softPenalties,
                    aligned: alignedCount,
                    opposing: opposingCount,
                    applicable: applicable.count,
                    agreement: agreement,
                    direction: consensusDirection
                )
            case .softPenalty(let amt, let detail):
                softPenalties.append(SoftPenalty(name: "With-Streak Fatigue", amount: amt, detail: detail))
            case .clear:
                break
            }
        }

        // 5b-2: Opposing S&R Wall Guard & Dynamic Expiry
        let wallResult = DynamicExpiryCalculator.evaluate(
            snapshot: snap,
            direction: consensusDirection,
            expiryOption: cfg.expiryOption
        )
        if cfg.isGateEnabled(.opposingSRWall) && wallResult.hitsWallVeto {
            return makeNoTrade(
                reasons: [String(
                    format: "NO TRADE — Opposing S&R Wall (%.2f bars < 0.50)",
                    locale: Locale(identifier: "en_US_POSIX"),
                    wallResult.barsToWall ?? 0.0
                )],
                regime: regime,
                voters: voters,
                softPenalties: softPenalties,
                aligned: alignedCount,
                opposing: opposingCount,
                applicable: applicable.count,
                agreement: agreement,
                direction: consensusDirection,
                barsToWall: wallResult.barsToWall,
                expirySec: wallResult.recommendedExpirySeconds
            )
        }

        // STEP 6: Normalized Unsigned Conviction Score s in [0, 1]
        let targetBias: MTFBias = (consensusDirection == .call) ? .call : .put
        let betaMTF: Double
        if bias1M == targetBias && bias5M == targetBias && bias10M == targetBias {
            betaMTF = 0.10
        } else if bias1M == targetBias && bias5M == targetBias && bias10M == .neutral {
            betaMTF = 0.05
        } else {
            betaMTF = 0.00
        }

        let totalSoftPenalty = min(0.25, softPenalties.reduce(0.0) { $0 + $1.amount })
        let rawBase = (sumAgreeWeight - sumOpposeWeight) / sumApplicableWeight
        let rawScore = QuantMath.clamp(rawBase + betaMTF - totalSoftPenalty, min: 0.0, max: 1.0)

        // STEP 7: Overflow-Safe Platt Calibration
        let calibratedPWin = input.plattState.predict(score: rawScore)

        // STEP 8: Quality & EV Payout Gate
        let ev = QuantMath.expectedValue(pWin: calibratedPWin, payoutRate: payout.rate)
        let minPWin = Double(cfg.minConfidencePercent) / 100.0
        let minPayout = Double(cfg.minPayoutPercent) / 100.0

        var weakReasons: [String] = []
        if calibratedPWin < minPWin {
            weakReasons.append(String(format: "Win Prob %.1f%% < %d%%", calibratedPWin * 100.0, cfg.minConfidencePercent))
        }
        if payout.rate < minPayout {
            weakReasons.append(String(format: "Payout %d%% < %d%%", payout.percentInt, cfg.minPayoutPercent))
        }
        if ev < cfg.minEVFloor {
            weakReasons.append(String(format: "EV %+.3f < %+.2f", ev, cfg.minEVFloor))
        }

        let verdict: SignalVerdict = weakReasons.isEmpty
            ? .strong(consensusDirection)
            : .weak(consensusDirection, reasons: weakReasons)

        return SignalDecisionTrace(
            symbolId: sym.id,
            displayName: sym.displayName,
            mode: mode,
            evaluatedAtWall: input.evaluatedAtWall,
            evalServerTime: snap.evalServerTime,
            verdict: verdict,
            consensusDirection: consensusDirection,
            recommendedExpirySeconds: wallResult.recommendedExpirySeconds,
            quotexExpirySeconds: input.quotexExpirySeconds,
            rawScore: rawScore,
            calibratedPWin: calibratedPWin,
            payoutRate: payout.rate,
            payoutSource: payout.source,
            payoutIsEstimated: payout.isEstimated,
            expectedValue: ev,
            alignedCount: alignedCount,
            opposingCount: opposingCount,
            applicableEnabledCount: applicable.count,
            agreementRatio: agreement,
            hurst: regime.hurst,
            efficiencyRatio10: regime.efficiencyRatio10,
            choppinessIndex14: regime.choppinessIndex14,
            barsToWall: wallResult.barsToWall,
            bias1M: bias1M,
            bias5M: bias5M,
            bias10M: bias10M,
            voterResults: voters,
            softPenalties: softPenalties,
            hardVetoes: [],
            contextBadges: badges,
            warmupTier: snap.warmupTier,
            freshnessTier: snap.freshnessTier,
            configSnapshotHash: hash
        )
    }

    /// Live Pre-Open Spike Monitor check during :45-:59 on armed signal cards.
    public static func shouldAbortPreOpenForSpike(snapshot: MTFMarketSnapshot, config: EngineConfigSnapshot) -> String? {
        guard config.isGateEnabled(.lastSecondSpikeGuard) else { return nil }
        if case .hardVeto(let detail) = LastSecondSpikeGuard.evaluate(
            snapshot: snapshot,
            mode: snapshot.symbol.mode,
            enforceTimingWindow: false
        ) {
            return detail
        }
        return nil
    }
}
