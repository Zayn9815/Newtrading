import XCTest
import SwiftData
@testable import ConfluenceQX
import QXSignalEngine

@MainActor
final class JournalAndCoordinatorTests: XCTestCase {

    private func makeCoordinator() -> JournalGraderCoordinator {
        let container = JournalContainerFactory.makeInMemoryContainer()
        let result = JournalContainerResult(container: container, usedInMemoryFallback: true, recoveryBannerMessage: nil)
        return JournalGraderCoordinator(containerResult: result)
    }

    private func makeTrace(
        symbol: CanonicalSymbol,
        verdict: SignalVerdict,
        evalServerTime: TimeInterval,
        expirySec: Int = 60,
        configHash: String = EngineConfigSnapshot.default.configSnapshotHash
    ) -> SignalDecisionTrace {
        SignalDecisionTrace(
            symbolId: symbol.id,
            displayName: symbol.displayName,
            mode: symbol.mode,
            evaluatedAtWall: Date(),
            evalServerTime: evalServerTime,
            verdict: verdict,
            consensusDirection: verdict.direction,
            recommendedExpirySeconds: expirySec,
            quotexExpirySeconds: expirySec,
            rawScore: 0.75,
            calibratedPWin: 0.718,
            payoutRate: 0.85,
            payoutSource: .webSocket,
            payoutIsEstimated: false,
            expectedValue: 0.328,
            alignedCount: 3,
            opposingCount: 0,
            applicableEnabledCount: 5,
            agreementRatio: 1.0,
            hurst: 0.65,
            efficiencyRatio10: 0.55,
            choppinessIndex14: 45.0,
            barsToWall: 2.0,
            bias1M: .call,
            bias5M: .call,
            bias10M: .call,
            voterResults: [
                VoterResult(id: OTCStrategyID.fairValueGap.rawValue, displayName: "FVG", vote: .call, reason: "FVG"),
                VoterResult(id: OTCStrategyID.marketStructure.rawValue, displayName: "BOS", vote: .call, reason: "BOS")
            ],
            softPenalties: [],
            hardVetoes: [],
            contextBadges: [],
            warmupTier: .fullMTF(bars1m: 199, bars5m: 39, bars10m: 19),
            freshnessTier: .fresh,
            configSnapshotHash: configHash
        )
    }

    func testDedupCadenceAnchoringAndLatePreviewExclusion() {
        let coord = makeCoordinator()
        let sym = SymbolNormalizer.normalize("EURUSD_otc")
        var agg = MTFCandleAggregator()
        let baseMinute: TimeInterval = 1_710_000_000 // exact :00

        // 1. :06-:44 preview-only must NEVER auto-log
        let midTrace = makeTrace(symbol: sym, verdict: .strong(.call), evalServerTime: baseMinute + 20.0)
        XCTAssertNil(coord.logSignalIfEligible(trace: midTrace, symbol: sym, aggregator: agg))

        // 2. .noTrade must NEVER auto-log even in :45-:59
        let noTradeTrace = makeTrace(symbol: sym, verdict: .noTrade(reasons: ["Chop"]), evalServerTime: baseMinute + 50.0)
        XCTAssertNil(coord.logSignalIfEligible(trace: noTradeTrace, symbol: sym, aggregator: agg))

        // 3. :45-:59 logs as scheduledAwaitingOpen and deduplicates on repeated calls
        let schedTrace = makeTrace(symbol: sym, verdict: .strong(.call), evalServerTime: baseMinute + 52.0)
        let rec1 = coord.logSignalIfEligible(trace: schedTrace, symbol: sym, aggregator: agg)
        let rec2 = coord.logSignalIfEligible(trace: schedTrace, symbol: sym, aggregator: agg)
        XCTAssertNotNil(rec1)
        XCTAssertEqual(rec1?.id, rec2?.id)
        XCTAssertEqual(rec1?.outcome, .scheduledAwaitingOpen)
        XCTAssertEqual(rec1?.entryEpochSeconds, Int64(baseMinute + 60.0))

        // 4. :00-:05 WITHOUT anchor tick/bar -> preview-only (nil)
        let unanchored = makeTrace(symbol: sym, verdict: .strong(.put), evalServerTime: baseMinute + 122.0)
        XCTAssertNil(coord.logSignalIfEligible(trace: unanchored, symbol: sym, aggregator: agg))

        // 5. :00-:05 WITH :00-:02 anchor tick -> bypasses scheduled directly into activeInTrade
        agg.ingestLiveTick(
            symbol: sym,
            priceDecimal: Decimal(string: "1.08500")!,
            priceDouble: 1.08500,
            serverTimestamp: baseMinute + 121.0,
            monotonicNowNs: 1_000_000_000
        )
        let anchored = coord.logSignalIfEligible(trace: unanchored, symbol: sym, aggregator: agg)
        XCTAssertNotNil(anchored)
        XCTAssertEqual(anchored?.outcome, .activeInTrade)
        XCTAssertEqual(anchored?.entryPricePips, 108500)
    }

    func testPreOpenSpikeAbortConfigInvalidationAndActiveReadOnlyLock() {
        let coord = makeCoordinator()
        let sym = SymbolNormalizer.normalize("EURUSD_otc")
        let agg = MTFCandleAggregator()
        let baseMinute: TimeInterval = 1_710_000_000

        // Schedule trade A
        let tA = makeTrace(symbol: sym, verdict: .strong(.call), evalServerTime: baseMinute + 50.0, configHash: "hashA")
        let recA = coord.logSignalIfEligible(trace: tA, symbol: sym, aggregator: agg)!
        XCTAssertEqual(recA.outcome, .scheduledAwaitingOpen)

        // Pre-open spike aborts in-place, retaining dedupKey
        coord.abortScheduledForSpike(symbolId: sym.id, reason: "3.4x vel")
        XCTAssertEqual(recA.outcome, .abortedPreOpen)
        XCTAssertEqual(coord.performanceSummary.abortedPreOpenCount, 1)
        XCTAssertEqual(coord.performanceSummary.decisiveCount, 0)

        // Schedule trade B on next minute and invalidate via config mutation
        let tB = makeTrace(symbol: sym, verdict: .strong(.call), evalServerTime: baseMinute + 110.0, configHash: "hashA")
        let recB = coord.logSignalIfEligible(trace: tB, symbol: sym, aggregator: agg)!
        coord.invalidateScheduledForConfigChange(newConfigHash: "hashB")
        XCTAssertEqual(recB.outcome, .abortedPreOpen)

        // Active trade C must NOT be aborted by spike or config change
        var aggC = MTFCandleAggregator()
        aggC.ingestLiveTick(symbol: sym, priceDecimal: Decimal(string: "1.09000")!, priceDouble: 1.09000, serverTimestamp: baseMinute + 181.0, monotonicNowNs: 2_000_000_000)
        let tC = makeTrace(symbol: sym, verdict: .strong(.call), evalServerTime: baseMinute + 182.0, configHash: "hashB")
        let recC = coord.logSignalIfEligible(trace: tC, symbol: sym, aggregator: aggC)!
        XCTAssertEqual(recC.outcome, .activeInTrade)

        coord.abortScheduledForSpike(symbolId: sym.id, reason: "Late spike")
        coord.invalidateScheduledForConfigChange(newConfigHash: "hashC")
        XCTAssertEqual(recC.outcome, .activeInTrade, "Active in-trade record must remain locked read-only")
    }

    func testTier1WSGradingTier2CandleGradingGraceWindowAndManualOverrideLock() {
        let coord = makeCoordinator()
        let sym = SymbolNormalizer.normalize("GBPUSD_otc")
        var agg = MTFCandleAggregator()
        let baseMinute: TimeInterval = 1_710_000_000

        // Create active CALL trade at baseMinute (expiry = baseMinute + 60)
        agg.ingestLiveTick(symbol: sym, priceDecimal: Decimal(string: "1.26000")!, priceDouble: 1.26000, serverTimestamp: baseMinute + 1.0, monotonicNowNs: 1_000_000_000)
        let trace = makeTrace(symbol: sym, verdict: .strong(.call), evalServerTime: baseMinute + 2.0, expirySec: 60)
        let rec = coord.logSignalIfEligible(trace: trace, symbol: sym, aggregator: agg)!

        // Enter 15s backfill grace window -> overdue time must NOT mark UNVERIFIED during grace
        coord.beginBackfillGraceWindow(monotonicNowNs: 10_000_000_000)
        agg.ingestLiveTick(symbol: sym, priceDecimal: Decimal(string: "1.26050")!, priceDouble: 1.26050, serverTimestamp: baseMinute + 120.0, monotonicNowNs: 12_000_000_000)
        coord.processAggregatorUpdate(aggregator: agg, monotonicNowNs: 12_000_000_000)
        XCTAssertEqual(rec.outcome, .activeInTrade, "15s BACKFILL_GRADING grace window must hold UNVERIFIED transition")

        // Tier-2 candle grading via closed bar at baseMinute (closeTime = baseMinute + 60)
        let closeBar = RawBar(
            openTime: baseMinute,
            closeTime: baseMinute + 60.0,
            open: 1.26000,
            high: 1.26100,
            low: 1.25950,
            close: 1.26080,
            openDecimal: Decimal(string: "1.26000")!,
            closeDecimal: Decimal(string: "1.26080")!
        )
        agg.ingestLiveClosedBar(symbol: sym, bar: closeBar, monotonicNowNs: 13_000_000_000)
        coord.processAggregatorUpdate(aggregator: agg, monotonicNowNs: 13_000_000_000)
        XCTAssertEqual(rec.outcome, .win)
        XCTAssertEqual(rec.gradingSource, .candleAggregator)

        // Manual override permanently locks against subsequent automated overwrites
        coord.applyManualOverride(recordId: rec.id, outcome: .loss)
        XCTAssertEqual(rec.outcome, .loss)
        XCTAssertEqual(rec.gradingSource, .manualOverride)

        coord.handleWSOrderClosed(
            orderId: "ord-1",
            symbol: sym,
            openPriceDecimal: Decimal(string: "1.26000")!,
            closePriceDecimal: Decimal(string: "1.26500")!,
            profitDecimal: Decimal(string: "8.50")!,
            direction: .call,
            openTime: baseMinute,
            closeTime: baseMinute + 60.0
        )
        XCTAssertEqual(rec.outcome, .loss, "Manual override must permanently lock record against WS/candle overwrites")
    }

    func testSettingsAlignmentGuardrails() {
        let suite = UserDefaults(suiteName: "qx.test.settings.\(UUID().uuidString)")!
        let settings = SettingsStore(defaults: suite)

        settings.otcMinAlignment = 4
        settings.enabledOTCStrategies = [.fairValueGap, .marketStructure]
        let status = settings.guardrailStatus(for: .otc)
        XCTAssertTrue(status.isThresholdUnreachable)
        settings.applyGuardrailFix(for: .otc)
        XCTAssertEqual(settings.otcMinAlignment, 2)

        settings.enabledOTCStrategies = []
        let disabledStatus = settings.guardrailStatus(for: .otc)
        XCTAssertTrue(disabledStatus.isPoolDisabled)
        settings.applyGuardrailFix(for: .otc)
        XCTAssertEqual(settings.enabledOTCStrategies.count, OTCStrategyID.allCases.count)
        XCTAssertEqual(settings.otcMinAlignment, 2)
    }
}
