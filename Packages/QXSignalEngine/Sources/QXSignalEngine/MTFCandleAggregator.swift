import Foundation

// MARK: - Monotonic Clock Utility (ContinuousClock ONLY — never pauses on sleep)

public enum MonotonicClock: Sendable {
    private static let origin: ContinuousClock.Instant = ContinuousClock.now

    /// Monotonically non-decreasing nanoseconds since process launch, based strictly on `ContinuousClock`.
    public static func nowNanoseconds() -> UInt64 {
        let elapsed = origin.duration(to: ContinuousClock.now)
        let (secs, attos) = elapsed.components
        let safeSecs = max(0, secs)
        let safeNs = max(0, attos / 1_000_000_000)
        return UInt64(safeSecs) &* 1_000_000_000 &+ UInt64(safeNs)
    }

    public static func secondsBetween(startNs: UInt64, endNs: UInt64) -> Double {
        guard endNs >= startNs else { return 0.0 }
        return Double(endNs - startNs) / 1_000_000_000.0
    }
}

// MARK: - Candle, Tick & Snapshot Models

public enum CandleSourceTag: String, Codable, Sendable, Equatable {
    case tickBuilt = "TICK_BUILT"
    case brokerFinal = "BROKER_FINAL"
}

public struct ClosedBar: Codable, Sendable, Equatable {
    public let openTime: TimeInterval
    public let closeTime: TimeInterval
    public let open: Double
    public let high: Double
    public let low: Double
    public let close: Double
    public let openDecimal: Decimal
    public let closeDecimal: Decimal
    public let volume: Double
    public let isClosed: Bool
    public let sourceTag: CandleSourceTag

    public var range: Double { max(0.0, high - low) }
    public var body: Double { abs(close - open) }
    public var isBullish: Bool { close > open }
    public var isBearish: Bool { close < open }

    public init(
        openTime: TimeInterval,
        closeTime: TimeInterval,
        open: Double,
        high: Double,
        low: Double,
        close: Double,
        openDecimal: Decimal? = nil,
        closeDecimal: Decimal? = nil,
        volume: Double = 0,
        isClosed: Bool = true,
        sourceTag: CandleSourceTag = .tickBuilt
    ) {
        self.openTime = openTime
        self.closeTime = closeTime
        self.open = open
        self.high = max(high, open, close)
        self.low = min(low, open, close)
        self.close = close
        let posix = Locale(identifier: "en_US_POSIX")
        self.openDecimal = openDecimal ?? Decimal(string: String(format: "%.8f", locale: posix, open), locale: posix) ?? Decimal(open)
        self.closeDecimal = closeDecimal ?? Decimal(string: String(format: "%.8f", locale: posix, close), locale: posix) ?? Decimal(close)
        self.volume = volume
        self.isClosed = isClosed
        self.sourceTag = sourceTag
    }
}

public struct PriceTick: Codable, Sendable, Equatable {
    public let priceDecimal: Decimal
    public let priceDouble: Double
    public let serverTimestamp: TimeInterval
    public let receivedAtMonotonicNs: UInt64
    public let volume: Double

    public init(
        priceDecimal: Decimal,
        priceDouble: Double,
        serverTimestamp: TimeInterval,
        receivedAtMonotonicNs: UInt64,
        volume: Double = 1.0
    ) {
        self.priceDecimal = priceDecimal
        self.priceDouble = priceDouble
        self.serverTimestamp = serverTimestamp
        self.receivedAtMonotonicNs = receivedAtMonotonicNs
        self.volume = volume
    }
}

public enum ClockSyncState: String, Codable, Sendable, Equatable {
    case unsynced = "UNSYNCED"
    case resyncing = "RESYNCING"
    case locked = "LOCKED"
}

public struct MTFMarketSnapshot: Sendable, Equatable {
    public let symbol: CanonicalSymbol
    public let bars1M: [ClosedBar]
    public let bars5M: [ClosedBar]
    public let bars10M: [ClosedBar]
    public let forming1M: ClosedBar?
    public let recentTicks: [PriceTick]
    public let latestTick: PriceTick?
    public let evalServerTime: TimeInterval
    public let serverTimeOffsetSeconds: Double
    public let clockSyncState: ClockSyncState
    public let freshnessTier: FeedFreshnessTier
    public let warmupTier: WarmupTier
    public let requiresLowerChartTimeframe: Bool
    public let awaitingGapBackfill: Bool
    public let pairAgeSeconds: Double
    public let socketAgeSeconds: Double

    public init(
        symbol: CanonicalSymbol,
        bars1M: [ClosedBar],
        bars5M: [ClosedBar],
        bars10M: [ClosedBar],
        forming1M: ClosedBar?,
        recentTicks: [PriceTick],
        latestTick: PriceTick?,
        evalServerTime: TimeInterval,
        serverTimeOffsetSeconds: Double,
        clockSyncState: ClockSyncState,
        freshnessTier: FeedFreshnessTier,
        warmupTier: WarmupTier,
        requiresLowerChartTimeframe: Bool,
        awaitingGapBackfill: Bool,
        pairAgeSeconds: Double,
        socketAgeSeconds: Double
    ) {
        self.symbol = symbol
        self.bars1M = bars1M
        self.bars5M = bars5M
        self.bars10M = bars10M
        self.forming1M = forming1M
        self.recentTicks = recentTicks
        self.latestTick = latestTick
        self.evalServerTime = evalServerTime
        self.serverTimeOffsetSeconds = serverTimeOffsetSeconds
        self.clockSyncState = clockSyncState
        self.freshnessTier = freshnessTier
        self.warmupTier = warmupTier
        self.requiresLowerChartTimeframe = requiresLowerChartTimeframe
        self.awaitingGapBackfill = awaitingGapBackfill
        self.pairAgeSeconds = pairAgeSeconds
        self.socketAgeSeconds = socketAgeSeconds
    }
}

// MARK: - Monotonic Clock Synchronizer

public struct MonotonicClockSync: Sendable {
    public private(set) var state: ClockSyncState = .unsynced
    public private(set) var offsetSeconds: Double = 0.0
    public private(set) var lastEvalServerTime: TimeInterval = 0.0

    private var offsetSamples: [Double] = []
    private var outlierCandidateOffsets: [Double] = []
    private var resyncFreshTickCount: Int = 0

    public init() {}

    public mutating func beginResync() {
        state = .resyncing
        resyncFreshTickCount = 0
        outlierCandidateOffsets.removeAll()
    }

    public mutating func reset() {
        state = .unsynced
        offsetSeconds = 0.0
        lastEvalServerTime = 0.0
        offsetSamples.removeAll()
        outlierCandidateOffsets.removeAll()
        resyncFreshTickCount = 0
    }

    /// Updates clock offset strictly from live ticks anchored to monotonic clock.
    public mutating func recordLiveTick(serverTimestamp: TimeInterval, monotonicNowNs: UInt64) {
        let monoSec = Double(monotonicNowNs) / 1_000_000_000.0
        let sampleOffset = serverTimestamp - monoSec

        if state == .unsynced {
            offsetSamples = [sampleOffset]
            offsetSeconds = sampleOffset
            state = .locked
            lastEvalServerTime = max(lastEvalServerTime, serverTimestamp)
            return
        }

        if state == .resyncing {
            resyncFreshTickCount += 1
            offsetSamples.append(sampleOffset)
            if offsetSamples.count > 25 {
                offsetSamples.removeFirst(offsetSamples.count - 25)
            }
            if resyncFreshTickCount >= 3 {
                offsetSeconds = median(offsetSamples)
                state = .locked
            }
            lastEvalServerTime = max(lastEvalServerTime, monoSec + offsetSeconds)
            return
        }

        // Outlier rejection (> 2.0s from current offset) unless 3 consecutive ticks agree within +-0.5s
        if abs(sampleOffset - offsetSeconds) > 2.0 {
            if let lastCand = outlierCandidateOffsets.last, abs(sampleOffset - lastCand) <= 0.5 {
                outlierCandidateOffsets.append(sampleOffset)
            } else {
                outlierCandidateOffsets = [sampleOffset]
            }
            if outlierCandidateOffsets.count >= 3 {
                offsetSamples = outlierCandidateOffsets
                offsetSeconds = median(offsetSamples)
                outlierCandidateOffsets.removeAll()
            }
        } else {
            outlierCandidateOffsets.removeAll()
            offsetSamples.append(sampleOffset)
            if offsetSamples.count > 25 {
                offsetSamples.removeFirst(offsetSamples.count - 25)
            }
            offsetSeconds = median(offsetSamples)
        }

        let computed = monoSec + offsetSeconds
        lastEvalServerTime = max(lastEvalServerTime, computed)
    }

    /// Monotonically non-decreasing server time estimate at `monotonicNowNs`.
    public mutating func evalServerTime(at monotonicNowNs: UInt64) -> TimeInterval {
        guard state != .unsynced else { return lastEvalServerTime }
        let monoSec = Double(monotonicNowNs) / 1_000_000_000.0
        let computed = monoSec + offsetSeconds
        if computed > lastEvalServerTime {
            lastEvalServerTime = computed
        }
        return lastEvalServerTime
    }

    public func peekEvalServerTime(at monotonicNowNs: UInt64) -> TimeInterval {
        guard state != .unsynced else { return lastEvalServerTime }
        let monoSec = Double(monotonicNowNs) / 1_000_000_000.0
        return max(lastEvalServerTime, monoSec + offsetSeconds)
    }

    private func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0.0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        if sorted.count % 2 == 0 {
            return (sorted[mid - 1] + sorted[mid]) * 0.5
        }
        return sorted[mid]
    }
}

// MARK: - Multi-Timeframe Candle Aggregator (1M / 5M / 10M)

public struct MTFCandleAggregator: Sendable {
    public static let max1MBars = 500
    public static let max5MBars = 150
    public static let max10MBars = 100
    public static let maxTicks = 300
    public static let softUnpinnedLRUCap = 10

    private struct SymbolBuffer: Sendable {
        var symbol: CanonicalSymbol
        var closed1M: [ClosedBar] = []
        var closed5M: [ClosedBar] = []
        var closed10M: [ClosedBar] = []
        var forming1M: ClosedBar?
        var ticks: [PriceTick] = []
        var lastFreshTickMonotonicNs: UInt64 = 0
        var lastDistinctServerTimestamp: TimeInterval = 0
        var lastServerTimestampChangedMonotonicNs: UInt64 = 0
        var lastTouchedMonotonicNs: UInt64 = 0
        var requiresLowerChartTimeframe: Bool = false
        var awaitingGapBackfill: Bool = false
    }

    private var buffers: [String: SymbolBuffer] = [:]
    private var pinnedSymbolIds: Set<String> = []
    public private(set) var clockSync = MonotonicClockSync()
    public private(set) var lastSocketTrafficMonotonicNs: UInt64 = 0

    public init() {}

    public var trackedSymbolIds: [String] {
        Array(buffers.keys).sorted()
    }

    public mutating func pin(symbolId: String) {
        pinnedSymbolIds.insert(symbolId)
    }

    public mutating func unpin(symbolId: String) {
        pinnedSymbolIds.remove(symbolId)
        enforceLRUCap()
    }

    public mutating func setPinnedSymbols(_ ids: Set<String>) {
        pinnedSymbolIds = ids
        enforceLRUCap()
    }

    public mutating func beginResyncOnWakeOrReconnect() {
        clockSync.beginResync()
    }

    public mutating func resetAll() {
        buffers.removeAll()
        clockSync.reset()
        lastSocketTrafficMonotonicNs = 0
    }

    public mutating func recordSocketActivity(monotonicNowNs: UInt64) {
        if monotonicNowNs > lastSocketTrafficMonotonicNs {
            lastSocketTrafficMonotonicNs = monotonicNowNs
        }
    }

    // MARK: - Path 1: Historical Backfill (Strictly Isolated — NEVER touches live clock/freshness)

    public mutating func ingestHistoricalBackfill(
        symbol: CanonicalSymbol,
        bars: [RawBar],
        periodSeconds: Int,
        monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()
    ) {
        guard !bars.isEmpty else { return }

        var buf = buffers[symbol.id] ?? SymbolBuffer(symbol: symbol)
        buf.symbol = symbol
        buf.lastTouchedMonotonicNs = monotonicNowNs

        if periodSeconds > 60 {
            buf.requiresLowerChartTimeframe = true
            buffers[symbol.id] = buf
            enforceLRUCap()
            return
        }

        buf.requiresLowerChartTimeframe = false

        // Normalize into 1-minute closed bars
        let incoming1M: [ClosedBar]
        if periodSeconds == 60 {
            incoming1M = bars.map { bar in
                let openBucket = floor(bar.openTime / 60.0) * 60.0
                return ClosedBar(
                    openTime: openBucket,
                    closeTime: openBucket + 60.0,
                    open: bar.open,
                    high: bar.high,
                    low: bar.low,
                    close: bar.close,
                    openDecimal: bar.openDecimal,
                    closeDecimal: bar.closeDecimal,
                    volume: bar.volume,
                    isClosed: true,
                    sourceTag: .brokerFinal
                )
            }
        } else {
            // periodSeconds < 60: floor-bucket into epoch-aligned 1m bars
            var grouped: [TimeInterval: [RawBar]] = [:]
            for bar in bars {
                let bucket = floor(bar.openTime / 60.0) * 60.0
                grouped[bucket, default: []].append(bar)
            }
            let sortedBuckets = grouped.keys.sorted()
            var built: [ClosedBar] = []
            for bucket in sortedBuckets {
                guard let items = grouped[bucket]?.sorted(by: { $0.openTime < $1.openTime }),
                      let first = items.first, let last = items.last else { continue }
                // Drop trailing potentially open bucket if it matches latest raw timestamp without full span
                let high = items.map(\.high).max() ?? first.high
                let low = items.map(\.low).min() ?? first.low
                let vol = items.reduce(0.0) { $0 + $1.volume }
                built.append(ClosedBar(
                    openTime: bucket,
                    closeTime: bucket + 60.0,
                    open: first.open,
                    high: high,
                    low: low,
                    close: last.close,
                    openDecimal: first.openDecimal,
                    closeDecimal: last.closeDecimal,
                    volume: vol,
                    isClosed: true,
                    sourceTag: .brokerFinal
                ))
            }
            incoming1M = built
        }

        // Deduplicate upsert by openTime, keeping brokerFinal authoritative over tickBuilt
        var byOpenTime: [TimeInterval: ClosedBar] = [:]
        for existing in buf.closed1M {
            byOpenTime[existing.openTime] = existing
        }
        for bar in incoming1M {
            byOpenTime[bar.openTime] = bar
        }

        var merged = byOpenTime.values.sorted { $0.openTime < $1.openTime }
        if merged.count > Self.max1MBars {
            merged.removeFirst(merged.count - Self.max1MBars)
        }
        buf.closed1M = merged
        buf.awaitingGapBackfill = false

        // Deterministically roll up 1m history into epoch-aligned complete 5m & 10m bars
        buf.closed5M = rollUp(from: buf.closed1M, bucketSeconds: 300, maxCount: Self.max5MBars)
        buf.closed10M = rollUp(from: buf.closed1M, bucketSeconds: 600, maxCount: Self.max10MBars)

        buffers[symbol.id] = buf
        enforceLRUCap()
    }

    // MARK: - Path 2: Live Tick & Live Closed Bar Ingestion

    @discardableResult
    public mutating func ingestLiveTick(
        symbol: CanonicalSymbol,
        priceDecimal: Decimal,
        priceDouble: Double,
        serverTimestamp: TimeInterval,
        volume: Double = 1.0,
        monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()
    ) -> [ClosedBar] {
        recordSocketActivity(monotonicNowNs: monotonicNowNs)
        clockSync.recordLiveTick(serverTimestamp: serverTimestamp, monotonicNowNs: monotonicNowNs)
        let evalTime = clockSync.evalServerTime(at: monotonicNowNs)

        var buf = buffers[symbol.id] ?? SymbolBuffer(symbol: symbol)
        buf.symbol = symbol
        buf.lastFreshTickMonotonicNs = monotonicNowNs
        buf.lastTouchedMonotonicNs = monotonicNowNs

        if abs(serverTimestamp - buf.lastDistinctServerTimestamp) > 1e-6 {
            buf.lastDistinctServerTimestamp = serverTimestamp
            buf.lastServerTimestampChangedMonotonicNs = monotonicNowNs
        } else if buf.lastServerTimestampChangedMonotonicNs == 0 {
            buf.lastServerTimestampChangedMonotonicNs = monotonicNowNs
        }

        let tick = PriceTick(
            priceDecimal: priceDecimal,
            priceDouble: priceDouble,
            serverTimestamp: serverTimestamp,
            receivedAtMonotonicNs: monotonicNowNs,
            volume: volume
        )
        buf.ticks.append(tick)
        if buf.ticks.count > Self.maxTicks {
            buf.ticks.removeFirst(buf.ticks.count - Self.maxTicks)
        }

        // Check for >65s bar gap (e.g. after backgrounding)
        let tickBucket = floor(serverTimestamp / 60.0) * 60.0
        var newlyClosed: [ClosedBar] = []

        if let existingForming = buf.forming1M {
            if tickBucket > existingForming.openTime {
                let gap = tickBucket - existingForming.openTime
                if gap > 65.0 && !buf.closed1M.isEmpty {
                    buf.awaitingGapBackfill = true
                }
                // Commit previous forming bar if its closeTime <= evalTime
                if existingForming.closeTime <= evalTime {
                    let closed = ClosedBar(
                        openTime: existingForming.openTime,
                        closeTime: existingForming.closeTime,
                        open: existingForming.open,
                        high: existingForming.high,
                        low: existingForming.low,
                        close: existingForming.close,
                        openDecimal: existingForming.openDecimal,
                        closeDecimal: existingForming.closeDecimal,
                        volume: existingForming.volume,
                        isClosed: true,
                        sourceTag: .tickBuilt
                    )
                    commitClosed1M(closed, into: &buf)
                    newlyClosed.append(closed)
                }
                buf.forming1M = ClosedBar(
                    openTime: tickBucket,
                    closeTime: tickBucket + 60.0,
                    open: priceDouble,
                    high: priceDouble,
                    low: priceDouble,
                    close: priceDouble,
                    openDecimal: priceDecimal,
                    closeDecimal: priceDecimal,
                    volume: volume,
                    isClosed: false,
                    sourceTag: .tickBuilt
                )
            } else if tickBucket == existingForming.openTime {
                buf.forming1M = ClosedBar(
                    openTime: existingForming.openTime,
                    closeTime: existingForming.closeTime,
                    open: existingForming.open,
                    high: max(existingForming.high, priceDouble),
                    low: min(existingForming.low, priceDouble),
                    close: priceDouble,
                    openDecimal: existingForming.openDecimal,
                    closeDecimal: priceDecimal,
                    volume: existingForming.volume + volume,
                    isClosed: false,
                    sourceTag: .tickBuilt
                )
            }
        } else {
            if let lastClosed = buf.closed1M.last, (tickBucket - lastClosed.closeTime) > 65.0 {
                buf.awaitingGapBackfill = true
            }
            buf.forming1M = ClosedBar(
                openTime: tickBucket,
                closeTime: tickBucket + 60.0,
                open: priceDouble,
                high: priceDouble,
                low: priceDouble,
                close: priceDouble,
                openDecimal: priceDecimal,
                closeDecimal: priceDecimal,
                volume: volume,
                isClosed: false,
                sourceTag: .tickBuilt
            )
        }

        buffers[symbol.id] = buf
        enforceLRUCap()
        return newlyClosed
    }

    /// Coalesced timer hook (called at boundary + 300ms) to commit forming 1m/5m/10m bars atomically
    /// when `bar.closeTime <= evalServerTime`.
    public mutating func flushClosedBoundaries(monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()) -> [String: [ClosedBar]] {
        let evalTime = clockSync.evalServerTime(at: monotonicNowNs)
        guard evalTime > 0 else { return [:] }

        var closedBySymbol: [String: [ClosedBar]] = [:]
        for symbolId in buffers.keys {
            guard var buf = buffers[symbolId], let forming = buf.forming1M else { continue }
            if forming.closeTime <= evalTime {
                let closed = ClosedBar(
                    openTime: forming.openTime,
                    closeTime: forming.closeTime,
                    open: forming.open,
                    high: forming.high,
                    low: forming.low,
                    close: forming.close,
                    openDecimal: forming.openDecimal,
                    closeDecimal: forming.closeDecimal,
                    volume: forming.volume,
                    isClosed: true,
                    sourceTag: .tickBuilt
                )
                commitClosed1M(closed, into: &buf)
                buf.forming1M = nil
                buffers[symbolId] = buf
                closedBySymbol[symbolId, default: []].append(closed)
            }
        }
        return closedBySymbol
    }

    /// Late authoritative broker-final 1m candle update (re-reduces parent 5m/10m for subsequent evaluations).
    public mutating func ingestLiveClosedBar(
        symbol: CanonicalSymbol,
        bar: RawBar,
        monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()
    ) {
        recordSocketActivity(monotonicNowNs: monotonicNowNs)
        var buf = buffers[symbol.id] ?? SymbolBuffer(symbol: symbol)
        buf.symbol = symbol
        buf.lastTouchedMonotonicNs = monotonicNowNs

        let openBucket = floor(bar.openTime / 60.0) * 60.0
        let closed = ClosedBar(
            openTime: openBucket,
            closeTime: openBucket + 60.0,
            open: bar.open,
            high: bar.high,
            low: bar.low,
            close: bar.close,
            openDecimal: bar.openDecimal,
            closeDecimal: bar.closeDecimal,
            volume: bar.volume,
            isClosed: true,
            sourceTag: .brokerFinal
        )
        commitClosed1M(closed, into: &buf)
        buffers[symbol.id] = buf
        enforceLRUCap()
    }

    // MARK: - Atomic Snapshot

    public func snapshot(
        for symbolId: String,
        monotonicNowNs: UInt64 = MonotonicClock.nowNanoseconds()
    ) -> MTFMarketSnapshot? {
        guard let buf = buffers[symbolId] else { return nil }
        let evalTime = clockSync.peekEvalServerTime(at: monotonicNowNs)

        // Strictly closed bars with closeTime <= evalServerTime (or historical backfill if live clock not yet locked)
        let closed1M: [ClosedBar]
        let closed5M: [ClosedBar]
        let closed10M: [ClosedBar]
        if evalTime > 0 {
            closed1M = buf.closed1M.filter { $0.isClosed && $0.closeTime <= evalTime }
            closed5M = buf.closed5M.filter { $0.isClosed && $0.closeTime <= evalTime }
            closed10M = buf.closed10M.filter { $0.isClosed && $0.closeTime <= evalTime }
        } else {
            closed1M = buf.closed1M.filter(\.isClosed)
            closed5M = buf.closed5M.filter(\.isClosed)
            closed10M = buf.closed10M.filter(\.isClosed)
        }

        let pairAge = buf.lastFreshTickMonotonicNs > 0
            ? MonotonicClock.secondsBetween(startNs: buf.lastFreshTickMonotonicNs, endNs: monotonicNowNs)
            : .infinity
        let socketAge = lastSocketTrafficMonotonicNs > 0
            ? MonotonicClock.secondsBetween(startNs: lastSocketTrafficMonotonicNs, endNs: monotonicNowNs)
            : .infinity
        let serverTsAge = buf.lastServerTimestampChangedMonotonicNs > 0
            ? MonotonicClock.secondsBetween(startNs: buf.lastServerTimestampChangedMonotonicNs, endNs: monotonicNowNs)
            : .infinity

        let freshness: FeedFreshnessTier
        if buf.awaitingGapBackfill {
            freshness = .stale(reason: "Reconnecting / Backfilling Gap")
        } else if clockSync.state == .resyncing {
            freshness = .stale(reason: "Clock Resyncing")
        } else if socketAge > 6.0 {
            freshness = .stale(reason: "Socket Silent >6s")
        } else if pairAge > 15.0 {
            freshness = .stale(reason: "Pair Silent >15s")
        } else if serverTsAge > 15.0 && buf.ticks.count >= 2 {
            freshness = .stale(reason: "Frozen Server Timestamp >15s")
        } else if pairAge > 3.0 {
            freshness = .quietDelayed(pairAgeSeconds: pairAge)
        } else if clockSync.state == .locked {
            freshness = .fresh
        } else {
            freshness = .stale(reason: "Clock Unsynced")
        }

        let warmup: WarmupTier
        if closed1M.count < 65 {
            warmup = .warmingUp(bars1m: closed1M.count)
        } else if closed1M.count < 150 || closed10M.count < 15 {
            warmup = .partial1M5M(bars1m: closed1M.count, bars10m: closed10M.count)
        } else {
            warmup = .fullMTF(bars1m: closed1M.count, bars5m: closed5M.count, bars10m: closed10M.count)
        }

        return MTFMarketSnapshot(
            symbol: buf.symbol,
            bars1M: closed1M,
            bars5M: closed5M,
            bars10M: closed10M,
            forming1M: buf.forming1M,
            recentTicks: buf.ticks,
            latestTick: buf.ticks.last,
            evalServerTime: evalTime,
            serverTimeOffsetSeconds: clockSync.offsetSeconds,
            clockSyncState: clockSync.state,
            freshnessTier: freshness,
            warmupTier: warmup,
            requiresLowerChartTimeframe: buf.requiresLowerChartTimeframe,
            awaitingGapBackfill: buf.awaitingGapBackfill,
            pairAgeSeconds: pairAge,
            socketAgeSeconds: socketAge
        )
    }

    /// Lookup closed 1m candle covering an exact epoch openTime (used for Tier-2 Journal grading).
    public func closed1MBar(for symbolId: String, openTime: TimeInterval) -> ClosedBar? {
        guard let buf = buffers[symbolId] else { return nil }
        let bucket = floor(openTime / 60.0) * 60.0
        return buf.closed1M.first { abs($0.openTime - bucket) < 0.5 }
    }

    /// Lookup first live tick within [epoch, epoch + maxWindowSeconds] (for `:00-:02` anchor verification).
    public func anchorTick(for symbolId: String, entryEpoch: TimeInterval, maxWindowSeconds: Double = 2.0) -> PriceTick? {
        guard let buf = buffers[symbolId] else { return nil }
        return buf.ticks.first { $0.serverTimestamp >= entryEpoch && $0.serverTimestamp <= entryEpoch + maxWindowSeconds }
    }

    // MARK: - Internal Roll-Up & LRU

    private func commitClosed1M(_ bar: ClosedBar, into buf: inout SymbolBuffer) {
        if let idx = buf.closed1M.lastIndex(where: { abs($0.openTime - bar.openTime) < 0.5 }) {
            // brokerFinal overrides tickBuilt; tickBuilt does not downgrade brokerFinal
            if bar.sourceTag == .brokerFinal || buf.closed1M[idx].sourceTag == .tickBuilt {
                buf.closed1M[idx] = bar
            }
        } else {
            buf.closed1M.append(bar)
            buf.closed1M.sort { $0.openTime < $1.openTime }
            if buf.closed1M.count > Self.max1MBars {
                buf.closed1M.removeFirst(buf.closed1M.count - Self.max1MBars)
            }
        }
        buf.closed5M = rollUp(from: buf.closed1M, bucketSeconds: 300, maxCount: Self.max5MBars)
        buf.closed10M = rollUp(from: buf.closed1M, bucketSeconds: 600, maxCount: Self.max10MBars)
    }

    /// Deterministically rolls up closed 1m bars into complete epoch-aligned higher-TF bars,
    /// discarding any leading or trailing incomplete stub.
    private func rollUp(from bars1M: [ClosedBar], bucketSeconds: Int, maxCount: Int) -> [ClosedBar] {
        let requiredCount = bucketSeconds / 60
        guard bars1M.count >= requiredCount else { return [] }
        let step = Double(bucketSeconds)

        var buckets: [TimeInterval: [ClosedBar]] = [:]
        for bar in bars1M {
            let bucketOpen = floor(bar.openTime / step) * step
            buckets[bucketOpen, default: []].append(bar)
        }

        var result: [ClosedBar] = []
        for bucketOpen in buckets.keys.sorted() {
            guard let constituents = buckets[bucketOpen]?.sorted(by: { $0.openTime < $1.openTime }),
                  constituents.count == requiredCount,
                  let first = constituents.first,
                  let last = constituents.last,
                  abs(first.openTime - bucketOpen) < 0.5,
                  abs(last.closeTime - (bucketOpen + step)) < 0.5 else {
                // Discard incomplete leading or trailing stubs
                continue
            }

            let high = constituents.map(\.high).max() ?? first.high
            let low = constituents.map(\.low).min() ?? first.low
            let vol = constituents.reduce(0.0) { $0 + $1.volume }
            let tag: CandleSourceTag = constituents.allSatisfy({ $0.sourceTag == .brokerFinal }) ? .brokerFinal : .tickBuilt

            result.append(ClosedBar(
                openTime: bucketOpen,
                closeTime: bucketOpen + step,
                open: first.open,
                high: high,
                low: low,
                close: last.close,
                openDecimal: first.openDecimal,
                closeDecimal: last.closeDecimal,
                volume: vol,
                isClosed: true,
                sourceTag: tag
            ))
        }

        if result.count > maxCount {
            result.removeFirst(result.count - maxCount)
        }
        return result
    }

    private mutating func enforceLRUCap() {
        let unpinned = buffers.keys.filter { !pinnedSymbolIds.contains($0) }
        guard buffers.count > Self.softUnpinnedLRUCap, !unpinned.isEmpty else { return }

        let targetUnpinnedBudget = max(0, Self.softUnpinnedLRUCap - pinnedSymbolIds.intersection(buffers.keys).count)
        guard unpinned.count > targetUnpinnedBudget else { return }

        let sortedUnpinned = unpinned.sorted { lhs, rhs in
            let lt = buffers[lhs]?.lastTouchedMonotonicNs ?? 0
            let rt = buffers[rhs]?.lastTouchedMonotonicNs ?? 0
            return lt < rt
        }
        let evictCount = unpinned.count - targetUnpinnedBudget
        for key in sortedUnpinned.prefix(evictCount) {
            buffers.removeValue(forKey: key)
        }
    }
}
