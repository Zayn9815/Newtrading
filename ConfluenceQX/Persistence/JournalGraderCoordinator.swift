import Foundation
import Observation
import SwiftData
import UIKit
import QXSignalEngine

// MARK: - Journal Performance & Breakdown Summaries

public struct StrategyWinRateRow: Identifiable, Sendable, Equatable {
    public var id: String { strategyId }
    public let strategyId: String
    public let displayName: String
    public let wins: Int
    public let losses: Int
    public let ties: Int

    public var decisiveCount: Int { wins + losses }
    public var winRatePercent: Double {
        guard decisiveCount > 0 else { return 0.0 }
        return (Double(wins) / Double(decisiveCount)) * 100.0
    }
}

public struct JournalPerformanceSummary: Sendable, Equatable {
    public let wins: Int
    public let losses: Int
    public let ties: Int
    public let unverifiedCount: Int
    public let abortedPreOpenCount: Int
    public let liveWins: Int
    public let liveLosses: Int
    public let otcWins: Int
    public let otcLosses: Int
    public let brierScore: Double?
    public let meanPredictedWinProb: Double?
    public let meanRealizedEV: Double?
    public let livePlatt: PlattCalibrationState
    public let otcPlatt: PlattCalibrationState
    public let strategyBreakdown: [StrategyWinRateRow]

    public var decisiveCount: Int { wins + losses }
    public var winRatePercent: Double {
        guard decisiveCount > 0 else { return 0.0 }
        return (Double(wins) / Double(decisiveCount)) * 100.0
    }
    public var liveWinRatePercent: Double {
        let d = liveWins + liveLosses
        return d > 0 ? (Double(liveWins) / Double(d)) * 100.0 : 0.0
    }
    public var otcWinRatePercent: Double {
        let d = otcWins + otcLosses
        return d > 0 ? (Double(otcWins) / Double(d)) * 100.0 : 0.0
    }
}

// MARK: - Root @MainActor Single-Writer Journal & Grader Coordinator

@MainActor
@Observable
public final class JournalGraderCoordinator {
    public let modelContainer: ModelContainer
    public let usedInMemoryFallback: Bool
    public let persistenceBannerMessage: String?

    public private(set) var livePlattState: PlattCalibrationState = .dayOnePrior(mode: .live)
    public private(set) var otcPlattState: PlattCalibrationState = .dayOnePrior(mode: .otc)
    public private(set) var performanceSummary: JournalPerformanceSummary
    public private(set) var openTrackedSymbolIds: Set<String> = []
    public private(set) var isInBackfillGraceWindow: Bool = false

    private var backfillGraceUntilMonotonicNs: UInt64 = 0
    private var lastHapticEntryEpoch: Int64 = 0
    private var lastPreparedHapticEpoch: Int64 = 0
    private var feedbackGenerator: UINotificationFeedbackGenerator?
    private let logger: ForensicLogger

    public init(
        containerResult: JournalContainerResult,
        logger: ForensicLogger = .shared
    ) {
        self.modelContainer = containerResult.container
        self.usedInMemoryFallback = containerResult.usedInMemoryFallback
        self.persistenceBannerMessage = containerResult.recoveryBannerMessage
        self.logger = logger
        self.performanceSummary = JournalPerformanceSummary(
            wins: 0,
            losses: 0,
            ties: 0,
            unverifiedCount: 0,
            abortedPreOpenCount: 0,
            liveWins: 0,
            liveLosses: 0,
            otcWins: 0,
            otcLosses: 0,
            brierScore: nil,
            meanPredictedWinProb: nil,
            meanRealizedEV: nil,
            livePlatt: .dayOnePrior(mode: .live),
            otcPlatt: .dayOnePrior(mode: .otc),
            strategyBreakdown: []
        )
        recomputeMetricsAndCalibration()
    }

    public func plattState(for mode: MarketMode) -> PlattCalibrationState {
        mode == .otc ? otcPlattState : livePlattState
    }

    // MARK: - 15-Second BACKFILL_GRADING Grace Window on Foreground Resume / Reconnect

    public func beginBackfillGraceWindow(monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()) {
        backfillGraceUntilMonotonicNs = monotonicNowNs &+ 15_000_000_000 // 15s
        isInBackfillGraceWindow = true
    }

    // MARK: - Auto-Log Signal (Zero await between dedup fetch & save)

    /// Logs `.strong` and `.weak` signals during `:45-:59` (scheduled) and `:00-:05` (anchored active).
    /// Returns the created/existing record or nil if signal is `.noTrade`, `:06-:44`, or `:00-:05` without anchor.
    @discardableResult
    public func logSignalIfEligible(
        trace: SignalDecisionTrace,
        symbol: CanonicalSymbol,
        aggregator: MTFCandleAggregator
    ) -> JournalTradeRecord? {
        guard let direction = trace.verdict.direction else {
            return nil // Never auto-log .noTrade
        }

        let evalSec = trace.evalServerTime
        guard evalSec > 0 else { return nil }
        let secInMinute = Int(floor(evalSec)) % 60

        let entryEpoch: Int64
        let initialOutcome: JournalOutcomeKind
        var entryPips: Int64 = 0

        if secInMinute >= 45 && secInMinute <= 59 {
            // :45-:59 -> schedule for upcoming :00
            entryEpoch = Int64(ceil(evalSec / 60.0) * 60.0)
            initialOutcome = .scheduledAwaitingOpen
        } else if secInMinute >= 0 && secInMinute <= 5 {
            // :00-:05 -> bypass scheduled ONLY if :00-:02 anchor exists, else preview-only
            entryEpoch = Int64(floor(evalSec / 60.0) * 60.0)
            if let anchorTick = aggregator.anchorTick(for: symbol.id, entryEpoch: TimeInterval(entryEpoch), maxWindowSeconds: 2.0) {
                entryPips = PipMath.toIntegerPips(anchorTick.priceDecimal, decimals: symbol.quotedDecimals)
                initialOutcome = .activeInTrade
            } else if let openBar = aggregator.closed1MBar(for: symbol.id, openTime: TimeInterval(entryEpoch)) {
                entryPips = PipMath.toIntegerPips(openBar.openDecimal, decimals: symbol.quotedDecimals)
                initialOutcome = .activeInTrade
            } else {
                return nil // Preview-only without :00-:02 anchor
            }
        } else {
            // :06-:44 -> Preview-only, NEVER auto-log
            return nil
        }

        let expirySec = max(60, trace.recommendedExpirySeconds)
        let expiryEpoch = entryEpoch + Int64(expirySec)
        let dedupKey = "\(symbol.id)|\(entryEpoch)|\(expirySec)"

        let context = modelContainer.mainContext
        // Strict single-writer synchronous query-before-insert with ZERO await
        let descriptor = FetchDescriptor<JournalTradeRecord>(
            predicate: #Predicate<JournalTradeRecord> { rec in
                rec.dedupKey == dedupKey
            }
        )
        if let existing = try? context.fetch(descriptor).first {
            return existing
        }

        let alignedCSV = trace.voterResults
            .filter { $0.isAvailable && $0.vote == direction }
            .map(\.id)
            .sorted()
            .joined(separator: ",")

        let record = JournalTradeRecord(
            dedupKey: dedupKey,
            symbolId: symbol.id,
            displayName: symbol.displayName,
            modeRaw: symbol.mode.rawValue,
            directionRaw: direction.rawValue,
            wasStrong: trace.verdict.isStrong,
            expirySeconds: expirySec,
            entryEpochSeconds: entryEpoch,
            expiryEpochSeconds: expiryEpoch,
            quotedDecimals: symbol.quotedDecimals,
            entryPricePips: entryPips,
            exitPricePips: 0,
            rawScore: trace.rawScore,
            calibratedPWin: trace.calibratedPWin,
            payoutRate: trace.payoutRate,
            expectedValue: trace.expectedValue,
            alignedStrategyIDsCSV: alignedCSV,
            configSnapshotHash: trace.configSnapshotHash,
            outcomeRaw: initialOutcome.rawValue,
            gradingSourceRaw: JournalGradingSource.pending.rawValue,
            abortReason: "",
            loggedAt: trace.evaluatedAtWall,
            gradedAt: nil
        )

        context.insert(record)
        do {
            try context.save()
        } catch {
            logger.logAuto(level: .error, subsystem: "Journal", "Failed saving journal record: \(error.localizedDescription)")
        }

        recomputeMetricsAndCalibration()
        return record
    }

    // MARK: - Pre-Open Spike Abort & Config Invalidation (Scheduled Only — Active Locked Read-Only)

    public func abortScheduledForSpike(symbolId: String, reason: String) {
        let scheduledRaw = JournalOutcomeKind.scheduledAwaitingOpen.rawValue
        let context = modelContainer.mainContext
        let descriptor = FetchDescriptor<JournalTradeRecord>(
            predicate: #Predicate<JournalTradeRecord> { rec in
                rec.symbolId == symbolId && rec.outcomeRaw == scheduledRaw
            }
        )
        guard let matches = try? context.fetch(descriptor), !matches.isEmpty else { return }

        for rec in matches {
            rec.outcomeRaw = JournalOutcomeKind.abortedPreOpen.rawValue
            rec.gradingSourceRaw = JournalGradingSource.aborted.rawValue
            rec.abortReason = "Spike Abort: \(reason)"
            rec.gradedAt = Date()
        }
        try? context.save()
        logger.log(level: .warn, subsystem: "Journal", message: "Aborted \(matches.count) scheduled record(s) on \(symbolId): \(reason)")
        recomputeMetricsAndCalibration()
    }

    public func invalidateScheduledForConfigChange(newConfigHash: String) {
        let scheduledRaw = JournalOutcomeKind.scheduledAwaitingOpen.rawValue
        let context = modelContainer.mainContext
        let descriptor = FetchDescriptor<JournalTradeRecord>(
            predicate: #Predicate<JournalTradeRecord> { rec in
                rec.outcomeRaw == scheduledRaw && rec.configSnapshotHash != newConfigHash
            }
        )
        guard let matches = try? context.fetch(descriptor), !matches.isEmpty else { return }

        for rec in matches {
            rec.outcomeRaw = JournalOutcomeKind.abortedPreOpen.rawValue
            rec.gradingSourceRaw = JournalGradingSource.aborted.rawValue
            rec.abortReason = "Config Mutated Pre-Open"
            rec.gradedAt = Date()
        }
        try? context.save()
        recomputeMetricsAndCalibration()
    }

    // MARK: - Tier-1 Grader: Quotex orders/closed WS Frame (Works Across Pair Switches)

    public func handleWSOrderClosed(
        orderId: String,
        symbol: CanonicalSymbol,
        openPriceDecimal: Decimal,
        closePriceDecimal: Decimal,
        profitDecimal: Decimal,
        direction: TradeDirection?,
        openTime: TimeInterval,
        closeTime: TimeInterval
    ) {
        let symId = symbol.id
        let activeRaw = JournalOutcomeKind.activeInTrade.rawValue
        let schedRaw = JournalOutcomeKind.scheduledAwaitingOpen.rawValue
        let unvRaw = JournalOutcomeKind.unverified.rawValue

        let context = modelContainer.mainContext
        let descriptor = FetchDescriptor<JournalTradeRecord>(
            predicate: #Predicate<JournalTradeRecord> { rec in
                rec.symbolId == symId && (rec.outcomeRaw == activeRaw || rec.outcomeRaw == schedRaw || rec.outcomeRaw == unvRaw)
            }
        )
        guard let candidates = try? context.fetch(descriptor), !candidates.isEmpty else { return }

        // Match closest open/close epoch within +-15s tolerance
        guard let matched = candidates.first(where: { rec in
            !rec.isLockedByManualOverride
                && abs(Double(rec.expiryEpochSeconds) - closeTime) <= 15.0
                && (openTime <= 0 || abs(Double(rec.entryEpochSeconds) - openTime) <= 15.0)
        }) else {
            return
        }

        let entryPips = PipMath.toIntegerPips(openPriceDecimal, decimals: matched.quotedDecimals)
        let exitPips = PipMath.toIntegerPips(closePriceDecimal, decimals: matched.quotedDecimals)
        let gradedOutcome = PipMath.gradeDirection(direction: matched.direction, entryPips: entryPips, exitPips: exitPips)

        matched.entryPricePips = entryPips
        matched.exitPricePips = exitPips
        matched.outcomeRaw = gradedOutcome.rawValue
        matched.gradingSourceRaw = JournalGradingSource.wsOrderClosed.rawValue
        matched.gradedAt = Date()

        try? context.save()
        logger.log(level: .info, subsystem: "Grader", message: "Tier-1 WS graded \(symId) (\(orderId)) -> \(gradedOutcome.rawValue)")
        recomputeMetricsAndCalibration()
    }

    // MARK: - Tier-2 Grader: MTFCandleAggregator Live & Backfill Closed Bars

    public func processAggregatorUpdate(
        aggregator: MTFCandleAggregator,
        monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()
    ) {
        let evalNow = aggregator.clockSync.peekEvalServerTime(at: monotonicNowNs)
        isInBackfillGraceWindow = monotonicNowNs < backfillGraceUntilMonotonicNs

        let schedRaw = JournalOutcomeKind.scheduledAwaitingOpen.rawValue
        let activeRaw = JournalOutcomeKind.activeInTrade.rawValue
        let unvRaw = JournalOutcomeKind.unverified.rawValue
        let context = modelContainer.mainContext

        let descriptor = FetchDescriptor<JournalTradeRecord>(
            predicate: #Predicate<JournalTradeRecord> { rec in
                rec.outcomeRaw == schedRaw || rec.outcomeRaw == activeRaw || rec.outcomeRaw == unvRaw
            }
        )
        guard let openRecords = try? context.fetch(descriptor), !openRecords.isEmpty else {
            return
        }

        var didMutate = false

        for rec in openRecords {
            if rec.isLockedByManualOverride { continue }

            // 1. Activate scheduled records once :00 arrives
            if rec.outcomeRaw == schedRaw {
                let entryTime = TimeInterval(rec.entryEpochSeconds)
                if let anchor = aggregator.anchorTick(for: rec.symbolId, entryEpoch: entryTime, maxWindowSeconds: 2.0) {
                    rec.entryPricePips = PipMath.toIntegerPips(anchor.priceDecimal, decimals: rec.quotedDecimals)
                    rec.outcomeRaw = activeRaw
                    didMutate = true
                } else if let openBar = aggregator.closed1MBar(for: rec.symbolId, openTime: entryTime) {
                    rec.entryPricePips = PipMath.toIntegerPips(openBar.openDecimal, decimals: rec.quotedDecimals)
                    rec.outcomeRaw = activeRaw
                    didMutate = true
                } else if evalNow > entryTime + 5.0 && !isInBackfillGraceWindow {
                    rec.outcomeRaw = unvRaw
                    didMutate = true
                }
            }

            // 2. Grade active (or recoverable unverified during backfill) records once expiry closed bar exists
            if rec.outcomeRaw == activeRaw || (rec.outcomeRaw == unvRaw && rec.entryPricePips > 0) {
                let finalBarOpenTime = TimeInterval(rec.expiryEpochSeconds - 60)
                if let finalBar = aggregator.closed1MBar(for: rec.symbolId, openTime: finalBarOpenTime) {
                    let exitPips = PipMath.toIntegerPips(finalBar.closeDecimal, decimals: rec.quotedDecimals)
                    let outcome = PipMath.gradeDirection(
                        direction: rec.direction,
                        entryPips: rec.entryPricePips,
                        exitPips: exitPips
                    )
                    rec.exitPricePips = exitPips
                    rec.outcomeRaw = outcome.rawValue
                    rec.gradingSourceRaw = JournalGradingSource.candleAggregator.rawValue
                    rec.gradedAt = Date()
                    didMutate = true
                } else if rec.outcomeRaw == activeRaw,
                          evalNow > TimeInterval(rec.expiryEpochSeconds) + 30.0,
                          !isInBackfillGraceWindow {
                    rec.outcomeRaw = unvRaw
                    didMutate = true
                }
            }
        }

        if didMutate {
            try? context.save()
            recomputeMetricsAndCalibration()
        }
    }

    // MARK: - Manual Override (Permanently Locks Record Against Automated Overwrites)

    public func applyManualOverride(recordId: UUID, outcome: JournalOutcomeKind) {
        guard outcome == .win || outcome == .loss || outcome == .tie else { return }
        let context = modelContainer.mainContext
        let descriptor = FetchDescriptor<JournalTradeRecord>(
            predicate: #Predicate<JournalTradeRecord> { rec in
                rec.id == recordId
            }
        )
        guard let rec = try? context.fetch(descriptor).first else { return }
        rec.outcomeRaw = outcome.rawValue
        rec.gradingSourceRaw = JournalGradingSource.manualOverride.rawValue
        rec.gradedAt = Date()
        try? context.save()
        logger.log(level: .info, subsystem: "Journal", message: "Manual override locked \(rec.symbolId) -> \(outcome.rawValue)")
        recomputeMetricsAndCalibration()
    }

    // MARK: - Non-UI Haptic Countdown Coordinator (Prepared :53-:54, Fired :55)

    public func evaluateHapticCountdown(
        evalServerTime: TimeInterval,
        hasArmedSignal: Bool,
        isForegroundTradeTab: Bool,
        isSheetPresented: Bool,
        isFeedAndClockHealthy: Bool,
        hapticsEnabled: Bool
    ) {
        guard hapticsEnabled, hasArmedSignal, isForegroundTradeTab, !isSheetPresented, isFeedAndClockHealthy, evalServerTime > 0 else {
            return
        }
        let sec = Int(floor(evalServerTime)) % 60
        let upcomingEpoch = Int64(ceil(evalServerTime / 60.0) * 60.0)

        if (sec == 53 || sec == 54) && lastPreparedHapticEpoch != upcomingEpoch {
            lastPreparedHapticEpoch = upcomingEpoch
            let gen = feedbackGenerator ?? UINotificationFeedbackGenerator()
            feedbackGenerator = gen
            gen.prepare()
        } else if sec == 55 && lastHapticEntryEpoch != upcomingEpoch {
            lastHapticEntryEpoch = upcomingEpoch
            let gen = feedbackGenerator ?? UINotificationFeedbackGenerator()
            feedbackGenerator = gen
            gen.notificationOccurred(.success)
        }
    }

    // MARK: - Metrics & Stratified Platt Calibration Recomputation

    public func recomputeMetricsAndCalibration() {
        let context = modelContainer.mainContext
        let allRecords = (try? context.fetch(FetchDescriptor<JournalTradeRecord>())) ?? []
        let dtos = allRecords.map { $0.toDTO() }

        var openSymbols: Set<String> = []
        var wins = 0, losses = 0, ties = 0, unverified = 0, aborted = 0
        var liveW = 0, liveL = 0, otcW = 0, otcL = 0
        var predSum = 0.0
        var evRealizedSum = 0.0
        var stratCounts: [String: (w: Int, l: Int, t: Int)] = [:]

        for rec in allRecords {
            switch rec.outcome {
            case .scheduledAwaitingOpen, .activeInTrade:
                openSymbols.insert(rec.symbolId)
            case .win:
                wins += 1
                if rec.mode == .live { liveW += 1 } else { otcW += 1 }
                predSum += rec.calibratedPWin
                evRealizedSum += rec.payoutRate
                for sid in rec.alignedStrategyIDs {
                    var c = stratCounts[sid] ?? (0, 0, 0)
                    c.w += 1
                    stratCounts[sid] = c
                }
            case .loss:
                losses += 1
                if rec.mode == .live { liveL += 1 } else { otcL += 1 }
                predSum += rec.calibratedPWin
                evRealizedSum -= 1.0
                for sid in rec.alignedStrategyIDs {
                    var c = stratCounts[sid] ?? (0, 0, 0)
                    c.l += 1
                    stratCounts[sid] = c
                }
            case .tie:
                ties += 1
                for sid in rec.alignedStrategyIDs {
                    var c = stratCounts[sid] ?? (0, 0, 0)
                    c.t += 1
                    stratCounts[sid] = c
                }
            case .unverified:
                unverified += 1
            case .abortedPreOpen:
                aborted += 1
            }
        }

        let livePlatt = PlattCalibrationState.refit(outcomes: dtos, mode: .live, warmStart: livePlattState)
        let otcPlatt = PlattCalibrationState.refit(outcomes: dtos, mode: .otc, warmStart: otcPlattState)
        self.livePlattState = livePlatt
        self.otcPlattState = otcPlatt
        self.openTrackedSymbolIds = openSymbols

        let decisive = wins + losses
        let breakdown = stratCounts.map { key, val in
            StrategyWinRateRow(
                strategyId: key,
                displayName: Self.strategyDisplayName(for: key),
                wins: val.w,
                losses: val.l,
                ties: val.t
            )
        }.sorted { lhs, rhs in
            if lhs.decisiveCount != rhs.decisiveCount { return lhs.decisiveCount > rhs.decisiveCount }
            return lhs.winRatePercent > rhs.winRatePercent
        }

        self.performanceSummary = JournalPerformanceSummary(
            wins: wins,
            losses: losses,
            ties: ties,
            unverifiedCount: unverified,
            abortedPreOpenCount: aborted,
            liveWins: liveW,
            liveLosses: liveL,
            otcWins: otcW,
            otcLosses: otcL,
            brierScore: QuantMath.brierScore(outcomes: dtos),
            meanPredictedWinProb: decisive > 0 ? predSum / Double(decisive) : nil,
            meanRealizedEV: decisive > 0 ? evRealizedSum / Double(decisive) : nil,
            livePlatt: livePlatt,
            otcPlatt: otcPlatt,
            strategyBreakdown: breakdown
        )
    }

    private static func strategyDisplayName(for id: String) -> String {
        if let live = LiveStrategyID(rawValue: id) { return live.displayName }
        if let otc = OTCStrategyID(rawValue: id) { return otc.displayName }
        return id
    }
}
