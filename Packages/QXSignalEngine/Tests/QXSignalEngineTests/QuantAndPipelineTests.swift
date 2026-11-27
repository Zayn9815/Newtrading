import XCTest
@testable import QXSignalEngine

final class QuantAndPipelineTests: XCTestCase {

    func testHurstAnisLloydERAndCI() {
        // Trending monotonic series -> high Hurst (> 0.65), high ER (~1.0), low CI
        var trendingBars: [ClosedBar] = []
        let base: TimeInterval = 1_710_000_000
        for i in 0..<100 {
            let open = 100.0 + Double(i) * 0.5
            let close = open + 0.45
            trendingBars.append(ClosedBar(
                openTime: base + Double(i) * 60,
                closeTime: base + Double(i + 1) * 60,
                open: open,
                high: close + 0.05,
                low: open - 0.05,
                close: close
            ))
        }
        let trendingMetrics = QuantMath.evaluateRegime(bars1M: trendingBars)
        XCTAssertGreaterThan(trendingMetrics.hurst, 0.60)
        XCTAssertGreaterThan(trendingMetrics.efficiencyRatio10, 0.90)
        XCTAssertFalse(trendingMetrics.isChoppyRandom)

        // Degenerate flat series -> zero-division guards return ER = 0, CI = 100
        let flatBars = (0..<70).map { i in
            ClosedBar(openTime: base + Double(i) * 60, closeTime: base + Double(i + 1) * 60, open: 1.1, high: 1.1, low: 1.1, close: 1.1)
        }
        XCTAssertEqual(QuantMath.computeER10(closes: flatBars.map(\.close)), 0.0)
        XCTAssertEqual(QuantMath.computeCI14(bars: flatBars), 100.0)
    }

    func testPlattPriorOverflowSafetyRefitAndClampedBUnbiased() {
        let prior = PlattCalibrationState.dayOnePrior(mode: .otc)
        XCTAssertEqual(prior.predict(score: 0.0), 0.50, accuracy: 1e-6)
        XCTAssertEqual(prior.predict(score: 0.50), 0.65135486, accuracy: 1e-4)
        XCTAssertEqual(prior.predict(score: 1.0), 0.77729986, accuracy: 1e-4)

        // Overflow safety on extreme values
        XCTAssertTrue(PlattCalibrationState.sigmoid(1000.0).isFinite)
        XCTAssertTrue(PlattCalibrationState.sigmoid(-1000.0).isFinite)

        // Below threshold (<30 total or <10 strong) stays on prior
        let tooFew = (0..<29).map { i in
            JournalOutcomeDTO(mode: .otc, wasStrong: true, rawScore: 0.7, calibratedPWin: 0.7, payoutRate: 0.85, outcome: i % 2 == 0 ? .win : .loss)
        }
        let notYet = PlattCalibrationState.refit(outcomes: tooFew, mode: .otc)
        XCTAssertFalse(notYet.isCalibrated)
        XCTAssertEqual(notYet.a, PlattCalibrationState.priorA)

        // Include both .strong (12) and .weak (24) = 36 decisive, plus ties/unverified/aborted ignored
        var outcomes: [JournalOutcomeDTO] = []
        for i in 0..<36 {
            let strong = i < 12
            let score = strong ? 0.85 : 0.35
            let win = strong ? (i % 6 != 0) : (i % 3 == 0)
            outcomes.append(JournalOutcomeDTO(
                mode: .otc,
                wasStrong: strong,
                rawScore: score,
                calibratedPWin: prior.predict(score: score),
                payoutRate: 0.85,
                outcome: win ? .win : .loss
            ))
        }
        // Excluded non-decisive records must not pollute counts
        outcomes.append(JournalOutcomeDTO(mode: .otc, wasStrong: true, rawScore: 0.9, calibratedPWin: 0.75, payoutRate: 0.85, outcome: .tie))
        outcomes.append(JournalOutcomeDTO(mode: .otc, wasStrong: true, rawScore: 0.9, calibratedPWin: 0.75, payoutRate: 0.85, outcome: .abortedPreOpen))

        let fitted = PlattCalibrationState.refit(outcomes: outcomes, mode: .otc)
        XCTAssertTrue(fitted.isCalibrated)
        XCTAssertEqual(fitted.totalDecisiveUsed, 36)
        XCTAssertEqual(fitted.strongDecisiveUsed, 12)
        XCTAssertGreaterThanOrEqual(fitted.a, PlattCalibrationState.minA)
        XCTAssertLessThanOrEqual(fitted.a, PlattCalibrationState.maxA)
        XCTAssertGreaterThan(fitted.predict(score: 0.85), fitted.predict(score: 0.35))

        // EV formula check
        let ev = QuantMath.expectedValue(pWin: 0.65, payoutRate: 0.85)
        XCTAssertEqual(ev, 0.65 * 0.85 - 0.35, accuracy: 1e-9)

        // Brier score check
        let brier = QuantMath.brierScore(outcomes: outcomes)
        XCTAssertNotNil(brier)
        XCTAssertGreaterThanOrEqual(brier!, 0.0)
        XCTAssertLessThanOrEqual(brier!, 1.0)
    }

    func testOTCPinBarPartitioningAndDirectionAwareStreakGuard() {
        let sym = SymbolNormalizer.normalize("EURUSD_otc")
        let base: TimeInterval = 1_710_000_000
        var bars: [ClosedBar] = []
        // 34 steady bars around 1.0800-1.0810
        for i in 0..<34 {
            let o = 1.0802 + Double(i % 3) * 0.0001
            bars.append(ClosedBar(openTime: base + Double(i) * 60, closeTime: base + Double(i + 1) * 60, open: o, high: o + 0.0003, low: o - 0.0002, close: o + 0.0001))
        }
        // Final bar pierces prior 10-bar low with a huge lower rejection wick (>= 60%) and closes inside range
        let sweepBar = ClosedBar(
            openTime: base + 34 * 60,
            closeTime: base + 35 * 60,
            open: 1.0803,
            high: 1.0805,
            low: 1.0785, // pierces prior low (~1.0800)
            close: 1.0804
        )
        bars.append(sweepBar)

        let snap = MTFMarketSnapshot(
            symbol: sym,
            bars1M: bars,
            bars5M: [],
            bars10M: [],
            forming1M: nil,
            recentTicks: [],
            latestTick: nil,
            evalServerTime: base + 35 * 60,
            serverTimeOffsetSeconds: 0,
            clockSyncState: .locked,
            freshnessTier: .fresh,
            warmupTier: .warmingUp(bars1m: bars.count),
            requiresLowerChartTimeframe: false,
            awaitingGapBackfill: false,
            pairAgeSeconds: 0.5,
            socketAgeSeconds: 0.5
        )
        let results = OTCStrategyVoters.evaluateAll(snapshot: snap, config: .default)
        let sweepVote = results.first { $0.id == OTCStrategyID.otcLiquiditySweep.rawValue }?.vote
        let srVote = results.first { $0.id == OTCStrategyID.srDynamicRoundNumbers.rawValue }?.vote
        XCTAssertEqual(sweepVote, .call)
        XCTAssertNil(srVote, "S&R voter must yield on swing pierce so 1 pin bar never double-counts")

        // Streak Exhaustion Guard: 8 bullish bars in a row -> Hard Veto on CALL, CLEAR on PUT (fading streak)
        var streakBars: [ClosedBar] = []
        for i in 0..<25 {
            let p = 1.0800 + Double(i) * 0.0005
            let isBull = i >= 17 || i % 2 == 0
            streakBars.append(ClosedBar(
                openTime: base + Double(i) * 60,
                closeTime: base + Double(i + 1) * 60,
                open: isBull ? p : p + 0.0004,
                high: p + 0.0005,
                low: p - 0.0001,
                close: isBull ? p + 0.0004 : p
            ))
        }
        let withStreak = StreakExhaustionGuard.evaluate(bars1M: streakBars, consensusDirection: .call)
        if case .hardVeto = withStreak {
            // expected
        } else {
            XCTFail("Expected Hard Veto when consensus aligns with 8-bar bullish streak, got \(withStreak)")
        }

        let fadeStreak = StreakExhaustionGuard.evaluate(bars1M: streakBars, consensusDirection: .put)
        XCTAssertEqual(fadeStreak, .clear, "Fading an overextended streak must never be penalized or vetoed")
    }

    func testPipelineShortCircuitsAndConflictGuard() {
        let sym = SymbolNormalizer.normalize("EURUSD")
        let base: TimeInterval = 1_710_000_000
        let bars = (0..<70).map { i in
            let p = 1.1000 + Double(i) * 0.0004
            return ClosedBar(openTime: base + Double(i) * 60, closeTime: base + Double(i + 1) * 60, open: p, high: p + 0.00045, low: p - 0.00005, close: p + 0.00038)
        }

        // 1. Stale Feed hard short-circuit (Step 1)
        let staleSnap = MTFMarketSnapshot(
            symbol: sym,
            bars1M: bars,
            bars5M: [],
            bars10M: [],
            forming1M: nil,
            recentTicks: [],
            latestTick: nil,
            evalServerTime: base + 70 * 60,
            serverTimeOffsetSeconds: 0,
            clockSyncState: .locked,
            freshnessTier: .stale(reason: "Socket Silent >6s"),
            warmupTier: .partial1M5M(bars1m: 70, bars10m: 7),
            requiresLowerChartTimeframe: false,
            awaitingGapBackfill: false,
            pairAgeSeconds: 20,
            socketAgeSeconds: 8
        )
        let staleTrace = SignalPipeline.evaluate(PipelineEvaluationInput(
            snapshot: staleSnap,
            config: .default,
            payoutResolution: PayoutResolution(rate: 0.85, isOpen: true, source: .webSocket, isEstimated: false),
            plattState: .dayOnePrior(mode: .live)
        ))
        XCTAssertTrue(staleTrace.verdict.isNoTrade)
        XCTAssertTrue(staleTrace.hardVetoes.first?.contains("Stale Feed") == true)

        // 2. Market Closed hard short-circuit (Step 2)
        let freshSnap = MTFMarketSnapshot(
            symbol: sym,
            bars1M: bars,
            bars5M: [],
            bars10M: [],
            forming1M: nil,
            recentTicks: [],
            latestTick: nil,
            evalServerTime: base + 70 * 60,
            serverTimeOffsetSeconds: 0,
            clockSyncState: .locked,
            freshnessTier: .fresh,
            warmupTier: .partial1M5M(bars1m: 70, bars10m: 7),
            requiresLowerChartTimeframe: false,
            awaitingGapBackfill: false,
            pairAgeSeconds: 0.5,
            socketAgeSeconds: 0.5
        )
        let closedTrace = SignalPipeline.evaluate(PipelineEvaluationInput(
            snapshot: freshSnap,
            config: .default,
            payoutResolution: PayoutResolution(rate: 0.0, isOpen: false, source: .webSocket, isEstimated: false),
            plattState: .dayOnePrior(mode: .live)
        ))
        XCTAssertTrue(closedTrace.verdict.isNoTrade)
        XCTAssertTrue(closedTrace.hardVetoes.first?.contains("Market Closed") == true)

        // 3. News Hard Veto on Live (Step 4)
        let newsTrace = SignalPipeline.evaluate(PipelineEvaluationInput(
            snapshot: freshSnap,
            config: .default,
            payoutResolution: PayoutResolution(rate: 0.85, isOpen: true, source: .webSocket, isEstimated: false),
            plattState: .dayOnePrior(mode: .live),
            calendarShield: .highHardVeto(eventTitle: "CPI y/y", minutesAway: 8)
        ))
        XCTAssertTrue(newsTrace.verdict.isNoTrade)
        XCTAssertTrue(newsTrace.hardVetoes.first?.contains("News Kill-Switch") == true)

        // 4. Deterministic configSnapshotHash changes on config mutation
        var cfg2 = EngineConfigSnapshot.default
        cfg2.minPayoutPercent = 85
        XCTAssertNotEqual(EngineConfigSnapshot.default.configSnapshotHash, cfg2.configSnapshotHash)
    }
}
