import Foundation

// MARK: - Causal Indicators & Support/Resistance Primitives

public struct CausalPivot: Sendable, Equatable {
    public let index: Int
    public let confirmedAtIndex: Int
    public let price: Double
    public let isHigh: Bool
}

public struct SRZone: Sendable, Equatable {
    public let level: Double
    public let touches: Int
    public let isRoundNumber: Bool
}

public enum TechnicalIndicators: Sendable {
    public static func ema(values: [Double], period: Int) -> [Double] {
        guard !values.isEmpty, period > 0 else { return [] }
        let k = 2.0 / Double(period + 1)
        var out: [Double] = [values[0]]
        out.reserveCapacity(values.count)
        for i in 1..<values.count {
            let next = values[i] * k + out[i - 1] * (1.0 - k)
            out.append(next)
        }
        return out
    }

    public static func sma(values: [Double], period: Int) -> Double? {
        guard values.count >= period, period > 0 else { return nil }
        let slice = values.suffix(period)
        return slice.reduce(0.0, +) / Double(period)
    }

    public static func stdDev(values: [Double], period: Int) -> Double? {
        guard values.count >= period, period > 1, let mean = sma(values: values, period: period) else {
            return nil
        }
        let slice = values.suffix(period)
        let variance = slice.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / Double(period)
        return sqrt(max(0.0, variance))
    }

    public static func atr(bars: [ClosedBar], period: Int = 14) -> Double {
        guard bars.count >= 2 else { return bars.last?.range ?? 0.0 }
        var trs: [Double] = []
        trs.reserveCapacity(bars.count - 1)
        for i in 1..<bars.count {
            let cur = bars[i]
            let prevClose = bars[i - 1].close
            let tr = max(cur.high - cur.low, max(abs(cur.high - prevClose), abs(cur.low - prevClose)))
            trs.append(tr)
        }
        let window = min(period, trs.count)
        guard window > 0 else { return 0.0 }
        var val = trs.prefix(window).reduce(0.0, +) / Double(window)
        if trs.count > window {
            for i in window..<trs.count {
                val = ((val * Double(window - 1)) + trs[i]) / Double(window)
            }
        }
        return val
    }

    public static func rsiSeries(closes: [Double], period: Int) -> [Double] {
        guard closes.count > period, period > 0 else { return [] }
        var avgGain = 0.0
        var avgLoss = 0.0
        for i in 1...period {
            let delta = closes[i] - closes[i - 1]
            if delta > 0 { avgGain += delta } else { avgLoss += -delta }
        }
        avgGain /= Double(period)
        avgLoss /= Double(period)

        var result = Array(repeating: 50.0, count: closes.count)
        func toRSI(_ g: Double, _ l: Double) -> Double {
            if l <= 1e-12 { return g <= 1e-12 ? 50.0 : 100.0 }
            let rs = g / l
            return 100.0 - (100.0 / (1.0 + rs))
        }
        result[period] = toRSI(avgGain, avgLoss)

        for i in (period + 1)..<closes.count {
            let delta = closes[i] - closes[i - 1]
            let gain = delta > 0 ? delta : 0.0
            let loss = delta < 0 ? -delta : 0.0
            avgGain = (avgGain * Double(period - 1) + gain) / Double(period)
            avgLoss = (avgLoss * Double(period - 1) + loss) / Double(period)
            result[i] = toRSI(avgGain, avgLoss)
        }
        return result
    }

    /// 00:00 UTC tick-volume VWAP; falls back to EMA(20) if total tick volume <= 0.
    public static func sessionVWAP(bars: [ClosedBar]) -> Double {
        guard let last = bars.last else { return 0.0 }
        let utcDayStart = floor(last.openTime / 86400.0) * 86400.0
        var pvSum = 0.0
        var vSum = 0.0
        for bar in bars where bar.openTime >= utcDayStart {
            if bar.volume > 0 {
                let typical = (bar.high + bar.low + bar.close) / 3.0
                pvSum += typical * bar.volume
                vSum += bar.volume
            }
        }
        if vSum > 0 {
            return pvSum / vSum
        }
        return ema(values: bars.map(\.close), period: 20).last ?? last.close
    }

    /// Strictly causal pivots: pivot at index `i` is only confirmed once `i + right < bars.count`.
    public static func causalPivots(bars: [ClosedBar], left: Int, right: Int) -> [CausalPivot] {
        guard bars.count > left + right else { return [] }
        var pivots: [CausalPivot] = []
        let lastPivotIdx = bars.count - 1 - right
        guard lastPivotIdx >= left else { return [] }

        for i in left...lastPivotIdx {
            let cur = bars[i]
            var isPivotHigh = true
            var isPivotLow = true
            for j in (i - left)...(i + right) where j != i {
                if bars[j].high >= cur.high { isPivotHigh = false }
                if bars[j].low <= cur.low { isPivotLow = false }
                if !isPivotHigh && !isPivotLow { break }
            }
            if isPivotHigh {
                pivots.append(CausalPivot(index: i, confirmedAtIndex: i + right, price: cur.high, isHigh: true))
            }
            if isPivotLow {
                pivots.append(CausalPivot(index: i, confirmedAtIndex: i + right, price: cur.low, isHigh: false))
            }
        }
        return pivots
    }

    /// Clusters confirmed pivot levels within `0.30 * ATR(14)` requiring >= 2 touches.
    public static func clusterSRZones(
        bars: [ClosedBar],
        atr14: Double,
        left: Int = 2,
        right: Int = 2
    ) -> [SRZone] {
        let pivots = causalPivots(bars: bars, left: left, right: right)
        guard !pivots.isEmpty else { return [] }
        let tolerance = max(atr14 * 0.30, 1e-9)

        var clusters: [[Double]] = []
        for p in pivots {
            var matchedIdx: Int?
            for idx in 0..<clusters.count {
                let avg = clusters[idx].reduce(0.0, +) / Double(clusters[idx].count)
                if abs(p.price - avg) <= tolerance {
                    matchedIdx = idx
                    break
                }
            }
            if let idx = matchedIdx {
                clusters[idx].append(p.price)
            } else {
                clusters.append([p.price])
            }
        }

        return clusters
            .filter { $0.count >= 2 }
            .map { pts in
                SRZone(
                    level: pts.reduce(0.0, +) / Double(pts.count),
                    touches: pts.count,
                    isRoundNumber: false
                )
            }
            .sorted { $0.level < $1.level }
    }

    public static func timeframeBias(bars: [ClosedBar], left: Int, right: Int) -> MTFBias {
        guard bars.count >= 15 else { return .neutral }
        let closes = bars.map(\.close)
        let ema9 = ema(values: closes, period: 9)
        let ema21 = ema(values: closes, period: 21)
        guard let e9 = ema9.last, let e21 = ema21.last, let last = bars.last else { return .neutral }

        let pivots = causalPivots(bars: bars, left: left, right: right)
        let recentHighs = pivots.filter(\.isHigh).suffix(2)
        let recentLows = pivots.filter { !$0.isHigh }.suffix(2)

        let bullishStructure = (recentHighs.count == 2 && recentHighs.last!.price > recentHighs.first!.price)
            || (recentLows.count == 2 && recentLows.last!.price > recentLows.first!.price)
        let bearishStructure = (recentHighs.count == 2 && recentHighs.last!.price < recentHighs.first!.price)
            || (recentLows.count == 2 && recentLows.last!.price < recentLows.first!.price)

        if e9 > e21 && last.close > e21 && !bearishStructure {
            return .call
        }
        if e9 < e21 && last.close < e21 && !bullishStructure {
            return .put
        }
        if bullishStructure && last.close >= e9 {
            return .call
        }
        if bearishStructure && last.close <= e9 {
            return .put
        }
        return .neutral
    }
}

// MARK: - Live Market Strategy Voters

public enum LiveStrategyVoters: Sendable {
    public static func evaluateAll(
        snapshot: MTFMarketSnapshot,
        config: EngineConfigSnapshot,
        spotLagSnapshot: SpotLagSnapshot?,
        monotonicNowNs: UInt64
    ) -> [VoterResult] {
        var results: [VoterResult] = []
        let bars = snapshot.bars1M

        if config.enabledLiveStrategies.contains(.microBOSPullback) {
            results.append(evalMicroBOSPullback(bars: bars))
        }
        if config.enabledLiveStrategies.contains(.bollingerSqueeze) {
            results.append(evalBollingerSqueeze(bars: bars, ticks: snapshot.recentTicks, evalTime: snapshot.evalServerTime))
        }
        if config.enabledLiveStrategies.contains(.rsiDivergence) {
            results.append(evalRSIDivergence(bars: bars, period: config.rsiPeriod.rawValue))
        }
        if config.enabledLiveStrategies.contains(.liveSRSweep) {
            results.append(evalLiveSRSweep(bars: bars))
        }
        if config.enabledLiveStrategies.contains(.crossVenueSpotLag) {
            results.append(SpotLagEvaluator.evaluate(
                symbol: snapshot.symbol,
                spotSnapshot: spotLagSnapshot,
                brokerTicks: snapshot.recentTicks,
                evalServerTime: snapshot.evalServerTime,
                monotonicNowNs: monotonicNowNs
            ))
        }
        return results
    }

    /// 1. Micro-BOS + EMA/VWAP Pullback (minBars = 60)
    private static func evalMicroBOSPullback(bars: [ClosedBar]) -> VoterResult {
        let id = LiveStrategyID.microBOSPullback
        guard bars.count >= 60 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 60 1M bars")
        }
        let closes = bars.map(\.close)
        let e9 = TechnicalIndicators.ema(values: closes, period: 9)
        let e21 = TechnicalIndicators.ema(values: closes, period: 21)
        let e50 = TechnicalIndicators.ema(values: closes, period: 50)
        let vwap = TechnicalIndicators.sessionVWAP(bars: bars)
        let atr14 = max(TechnicalIndicators.atr(bars: bars, period: 14), 1e-9)

        guard let cur = bars.last, let c9 = e9.last, let c21 = e21.last, let c50 = e50.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No bars")
        }

        let pivots = TechnicalIndicators.causalPivots(bars: bars.dropLast().map { $0 }, left: 2, right: 2)
        let lastSwingHigh = pivots.last(where: \.isHigh)?.price
        let lastSwingLow = pivots.last(where: { !$0.isHigh })?.price

        let stackedBull = c9 > c21 && c21 > c50 && cur.close >= vwap
        let stackedBear = c9 < c21 && c21 < c50 && cur.close <= vwap

        let pullbackTol = 0.25 * atr14
        let nearBullSupport = abs(cur.low - c9) <= pullbackTol || abs(cur.low - c21) <= pullbackTol || abs(cur.low - vwap) <= pullbackTol
        let nearBearResist = abs(cur.high - c9) <= pullbackTol || abs(cur.high - c21) <= pullbackTol || abs(cur.high - vwap) <= pullbackTol

        if stackedBull && nearBullSupport && cur.isBullish {
            if let sh = lastSwingHigh, bars.suffix(5).contains(where: { $0.close > sh }) {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "EMA 9>21>50 + VWAP pullback after bull BOS")
            }
        }
        if stackedBear && nearBearResist && cur.isBearish {
            if let sl = lastSwingLow, bars.suffix(5).contains(where: { $0.close < sl }) {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "EMA 9<21<50 + VWAP pullback after bear BOS")
            }
        }
        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No stacked EMA/VWAP BOS pullback")
    }

    /// 2. Bollinger Squeeze Breakout (minBars = 50)
    private static func evalBollingerSqueeze(bars: [ClosedBar], ticks: [PriceTick], evalTime: TimeInterval) -> VoterResult {
        let id = LiveStrategyID.bollingerSqueeze
        guard bars.count >= 50 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 50 1M bars")
        }

        let closes = bars.map(\.close)
        var widths: [Double] = []
        widths.reserveCapacity(bars.count)

        for i in 19..<bars.count {
            let slice = Array(closes[(i - 19)...i])
            let mean = slice.reduce(0.0, +) / 20.0
            let variance = slice.reduce(0.0) { $0 + ($1 - mean) * ($1 - mean) } / 20.0
            let sd = sqrt(max(0.0, variance))
            let width = mean > 0 ? (4.0 * sd / mean) : 0.0
            widths.append(width)
        }

        guard widths.count >= 25 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "Insufficient BB width history")
        }

        let recent50 = Array(widths.suffix(50))
        let sortedWidths = recent50.sorted()
        let p20Index = max(0, Int(Double(sortedWidths.count) * 0.20) - 1)
        let p20Threshold = sortedWidths[p20Index]

        // Prior bar was in bottom 20th percentile squeeze
        let prevWidth = widths[widths.count - 2]
        let isSqueeze = prevWidth <= p20Threshold

        // Current BB(20, 2.0) on bar t-1 before breakout or bar t
        let prevSlice = Array(closes[(closes.count - 21)..<(closes.count - 1)])
        let mid = prevSlice.reduce(0.0, +) / 20.0
        let sd = sqrt(max(0.0, prevSlice.reduce(0.0) { $0 + ($1 - mid) * ($1 - mid) } / 20.0))
        let upper = mid + 2.0 * sd
        let lower = mid - 2.0 * sd

        // Tick velocity >= 1.5x 60s baseline (fallback to candle range expansion if live ticks sparse in unit tests)
        let last10sCount = ticks.filter { evalTime - $0.serverTimestamp <= 10.0 }.count
        let last60sCount = ticks.filter { evalTime - $0.serverTimestamp <= 60.0 }.count
        let velocityOK: Bool
        if last60sCount >= 6 {
            let baselinePer10s = Double(last60sCount) / 6.0
            velocityOK = Double(last10sCount) >= 1.5 * baselinePer10s
        } else {
            let atr14 = TechnicalIndicators.atr(bars: bars, period: 14)
            velocityOK = (bars.last?.range ?? 0) >= 1.2 * atr14
        }

        guard let cur = bars.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No bar")
        }

        if isSqueeze && velocityOK {
            if cur.close > upper {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "BB(20,2) squeeze breakout UP + velocity")
            }
            if cur.close < lower {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "BB(20,2) squeeze breakout DOWN + velocity")
            }
        }
        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No BB squeeze breakout")
    }

    /// 3. RSI (7/14) Divergence (minBars = 60, pivots L=3, R=2, separation 5-30 bars, min RSI delta >= 3.0)
    private static func evalRSIDivergence(bars: [ClosedBar], period: Int) -> VoterResult {
        let id = LiveStrategyID.rsiDivergence
        guard bars.count >= 60 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 60 1M bars")
        }

        let closes = bars.map(\.close)
        let rsi = TechnicalIndicators.rsiSeries(closes: closes, period: period)
        let pivots = TechnicalIndicators.causalPivots(bars: bars, left: 3, right: 2)

        let lows = pivots.filter { !$0.isHigh }
        if lows.count >= 2 {
            let p2 = lows[lows.count - 1]
            let p1 = lows[lows.count - 2]
            let sep = p2.index - p1.index
            let recency = (bars.count - 1) - p2.confirmedAtIndex
            if sep >= 5 && sep <= 30 && recency <= 5 {
                let rsiDelta = rsi[p2.index] - rsi[p1.index]
                if p2.price < p1.price && rsiDelta >= 3.0 {
                    return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Bullish RSI(\(period)) divergence (+\(String(format: "%.1f", rsiDelta)))")
                }
            }
        }

        let highs = pivots.filter(\.isHigh)
        if highs.count >= 2 {
            let p2 = highs[highs.count - 1]
            let p1 = highs[highs.count - 2]
            let sep = p2.index - p1.index
            let recency = (bars.count - 1) - p2.confirmedAtIndex
            if sep >= 5 && sep <= 30 && recency <= 5 {
                let rsiDelta = rsi[p1.index] - rsi[p2.index]
                if p2.price > p1.price && rsiDelta >= 3.0 {
                    return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Bearish RSI(\(period)) divergence (-\(String(format: "%.1f", rsiDelta)))")
                }
            }
        }

        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No confirmed RSI divergence")
    }

    /// 4. Live S&R + Liquidity Sweep Reversal (minBars = 50)
    private static func evalLiveSRSweep(bars: [ClosedBar]) -> VoterResult {
        let id = LiveStrategyID.liveSRSweep
        guard bars.count >= 50, let cur = bars.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 50 1M bars")
        }

        let priorBars = Array(bars.dropLast())
        let atr14 = max(TechnicalIndicators.atr(bars: priorBars, period: 14), 1e-9)
        let zones = TechnicalIndicators.clusterSRZones(bars: priorBars, atr14: atr14, left: 2, right: 2)
        guard !zones.isEmpty else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No S&R zones (>=2 touches)")
        }

        for zone in zones {
            // Swept below support and closed back above zone
            if cur.low < zone.level && cur.close > zone.level && (zone.level - cur.low) >= 0.15 * atr14 {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Swept support zone & closed inside")
            }
            // Swept above resistance and closed back below zone
            if cur.high > zone.level && cur.close < zone.level && (cur.high - zone.level) >= 0.15 * atr14 {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Swept resistance zone & closed inside")
            }
        }

        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No S&R liquidity sweep")
    }
}

// MARK: - OTC Market Strategy Voters (Strictly Partitioned — Zero Pin-Bar Triple Counting)

public enum OTCStrategyVoters: Sendable {
    public static func evaluateAll(
        snapshot: MTFMarketSnapshot,
        config: EngineConfigSnapshot
    ) -> [VoterResult] {
        var results: [VoterResult] = []
        let bars1M = snapshot.bars1M
        let bars5M = snapshot.bars5M

        if config.enabledOTCStrategies.contains(.fairValueGap) {
            results.append(evalFVG(bars1M: bars1M, bars5M: bars5M))
        }
        if config.enabledOTCStrategies.contains(.marketStructure) {
            results.append(evalMarketStructure(bars1M: bars1M))
        }
        if config.enabledOTCStrategies.contains(.srDynamicRoundNumbers) {
            results.append(evalSRDynamicRoundNumbers(bars1M: bars1M, symbol: snapshot.symbol))
        }
        if config.enabledOTCStrategies.contains(.otcLiquiditySweep) {
            results.append(evalOTCLiquiditySweep(bars1M: bars1M))
        }
        if config.enabledOTCStrategies.contains(.momentumMeanReversion) {
            results.append(evalTwoCandleRejection(bars1M: bars1M))
        }
        if config.enabledOTCStrategies.contains(.retailFOMOFade) {
            results.append(evalRetailFOMOFade(bars1M: bars1M, symbol: snapshot.symbol))
        }
        return results
    }

    /// 1. Fair Value Gaps (FVG): minGap >= 0.25 * ATR(14), max age 30 bars, mitigated at >= 50% fill, 5m confluence.
    private static func evalFVG(bars1M: [ClosedBar], bars5M: [ClosedBar]) -> VoterResult {
        let id = OTCStrategyID.fairValueGap
        guard bars1M.count >= 30, let cur = bars1M.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 30 1M bars")
        }

        let atr14 = max(TechnicalIndicators.atr(bars: bars1M, period: 14), 1e-9)
        let minGap = 0.25 * atr14
        let startScan = max(2, bars1M.count - 30)

        var activeBullFVG: (low: Double, high: Double)?
        var activeBearFVG: (low: Double, high: Double)?

        for i in startScan..<(bars1M.count - 1) {
            let b0 = bars1M[i - 2]
            let b2 = bars1M[i]

            // Bullish FVG: b2.low > b0.high
            if b2.low - b0.high >= minGap {
                let gapLow = b0.high
                let gapHigh = b2.low
                let mid = (gapLow + gapHigh) * 0.5
                let mitigatedEarlier = bars1M[(i + 1)..<(bars1M.count - 1)].contains { $0.low <= mid }
                if !mitigatedEarlier {
                    activeBullFVG = (gapLow, gapHigh)
                }
            }
            // Bearish FVG: b0.low > b2.high
            if b0.low - b2.high >= minGap {
                let gapLow = b2.high
                let gapHigh = b0.low
                let mid = (gapLow + gapHigh) * 0.5
                let mitigatedEarlier = bars1M[(i + 1)..<(bars1M.count - 1)].contains { $0.high >= mid }
                if !mitigatedEarlier {
                    activeBearFVG = (gapLow, gapHigh)
                }
            }
        }

        let bias5M = TechnicalIndicators.timeframeBias(bars: bars5M, left: 3, right: 3)

        if let bull = activeBullFVG, cur.low <= bull.high && cur.close > bull.low {
            let bonus = (bias5M == .call) ? " + 5M confluence" : ""
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Unmitigated Bullish FVG tap\(bonus)")
        }
        if let bear = activeBearFVG, cur.high >= bear.low && cur.close < bear.high {
            let bonus = (bias5M == .put) ? " + 5M confluence" : ""
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Unmitigated Bearish FVG tap\(bonus)")
        }
        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No active FVG reaction")
    }

    /// 2. Market Structure (HH/HL/LH/LL): confirmed swings (L=3, R=2), body-close BOS/CHoCH valid <= 5 bars.
    private static func evalMarketStructure(bars1M: [ClosedBar]) -> VoterResult {
        let id = OTCStrategyID.marketStructure
        guard bars1M.count >= 30 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 30 1M bars")
        }

        let pivots = TechnicalIndicators.causalPivots(bars: bars1M, left: 3, right: 2)
        guard let lastHigh = pivots.last(where: \.isHigh),
              let lastLow = pivots.last(where: { !$0.isHigh }) else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No confirmed swings")
        }

        let scanStart = max(0, bars1M.count - 5)
        var bullBOSIdx: Int?
        var bearBOSIdx: Int?

        for i in scanStart..<bars1M.count {
            if i > lastHigh.confirmedAtIndex && bars1M[i].close > lastHigh.price {
                bullBOSIdx = i
            }
            if i > lastLow.confirmedAtIndex && bars1M[i].close < lastLow.price {
                bearBOSIdx = i
            }
        }

        if let b = bullBOSIdx, (bearBOSIdx == nil || b > bearBOSIdx!) {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Body-close Bullish BOS/CHoCH (<=5 bars)")
        }
        if let s = bearBOSIdx, (bullBOSIdx == nil || s > bullBOSIdx!) {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Body-close Bearish BOS/CHoCH (<=5 bars)")
        }
        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No recent BOS/CHoCH")
    }

    /// 3. S&R + Dynamic Round Numbers: fires ONLY on clean zone bounce WITHOUT piercing prior 10-bar swing extreme.
    private static func evalSRDynamicRoundNumbers(bars1M: [ClosedBar], symbol: CanonicalSymbol) -> VoterResult {
        let id = OTCStrategyID.srDynamicRoundNumbers
        guard bars1M.count >= 30, let cur = bars1M.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 30 1M bars")
        }

        let prior = Array(bars1M.dropLast())
        let atr14 = max(TechnicalIndicators.atr(bars: prior, period: 14), 1e-9)

        // Partition guard: if current bar pierced prior 10-bar swing extreme, yield exclusively to Liquidity Sweep voter
        let last10 = prior.suffix(10)
        let prior10High = last10.map(\.high).max() ?? Double.greatestFiniteMagnitude
        let prior10Low = last10.map(\.low).min() ?? -Double.greatestFiniteMagnitude
        if cur.high > prior10High || cur.low < prior10Low {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "Swing pierce yielded to Liquidity Sweep")
        }

        var levels = TechnicalIndicators.clusterSRZones(bars: prior, atr14: atr14, left: 2, right: 2).map(\.level)
        let (minorStep, majorStep) = SymbolNormalizer.roundGridStep(for: symbol, referencePrice: cur.close)
        if minorStep > 0 {
            let nearestMinor = (cur.close / minorStep).rounded() * minorStep
            let nearestMajor = (cur.close / majorStep).rounded() * majorStep
            levels.append(nearestMinor)
            levels.append(nearestMajor)
        }

        let tol = 0.30 * atr14
        for lvl in levels {
            // Clean support bounce (does not break below lvl by sweep margin, closes bullish above)
            if abs(cur.low - lvl) <= tol && cur.low >= lvl - 0.10 * atr14 && cur.close > lvl && cur.isBullish {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Clean S&R / Round-Grid support bounce")
            }
            // Clean resistance rejection
            if abs(cur.high - lvl) <= tol && cur.high <= lvl + 0.10 * atr14 && cur.close < lvl && cur.isBearish {
                return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Clean S&R / Round-Grid resistance bounce")
            }
        }
        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No clean S&R / Round-Number bounce")
    }

    /// 4. OTC Liquidity Sweep / Wick-Trap Reversal:
    /// Fires EXCLUSIVELY on candles with range >= 0.5*ATR(14) piercing prior 10-bar swing extreme with >= 60% rejection wick and closing back inside.
    private static func evalOTCLiquiditySweep(bars1M: [ClosedBar]) -> VoterResult {
        let id = OTCStrategyID.otcLiquiditySweep
        guard bars1M.count >= 30, let cur = bars1M.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 30 1M bars")
        }

        let prior = Array(bars1M.dropLast())
        let atr14 = max(TechnicalIndicators.atr(bars: prior, period: 14), 1e-9)
        guard cur.range >= 0.5 * atr14, cur.range > 1e-12 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "Bar range < 0.5 ATR")
        }

        let last10 = prior.suffix(10)
        guard let swingHigh = last10.map(\.high).max(),
              let swingLow = last10.map(\.low).min() else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No prior 10-bar range")
        }

        let upperWick = cur.high - max(cur.open, cur.close)
        let lowerWick = min(cur.open, cur.close) - cur.low

        // Bearish wick trap: pierced swing high, >= 60% upper wick, closed back inside (<= swingHigh)
        if cur.high > swingHigh && cur.close <= swingHigh && (upperWick / cur.range) >= 0.60 {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Pierced 10-bar high with >=60% upper wick trap")
        }
        // Bullish wick trap: pierced swing low, >= 60% lower wick, closed back inside (>= swingLow)
        if cur.low < swingLow && cur.close >= swingLow && (lowerWick / cur.range) >= 0.60 {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Pierced 10-bar low with >=60% lower wick trap")
        }

        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No >=60% wick-trap sweep")
    }

    /// 5. Short-TF Momentum & Mean-Reversion Rejection:
    /// Strictly a 2-candle reversal body shift (Bar -1 opposite color to Bar -2, engulfing Bar -2 body >= 1.1x with body >= 0.4 * ATR(14)).
    private static func evalTwoCandleRejection(bars1M: [ClosedBar]) -> VoterResult {
        let id = OTCStrategyID.momentumMeanReversion
        guard bars1M.count >= 30 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 30 1M bars")
        }

        let bar1 = bars1M[bars1M.count - 1]
        let bar2 = bars1M[bars1M.count - 2]
        let atr14 = max(TechnicalIndicators.atr(bars: Array(bars1M.dropLast()), period: 14), 1e-9)

        guard bar1.body >= 0.4 * atr14, bar2.body > 1e-12 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "Body below 0.4 ATR threshold")
        }

        if bar1.isBullish && bar2.isBearish && bar1.body >= 1.1 * bar2.body {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "2-bar bullish engulfing reversal (>=1.1x body)")
        }
        if bar1.isBearish && bar2.isBullish && bar1.body >= 1.1 * bar2.body {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "2-bar bearish engulfing reversal (>=1.1x body)")
        }
        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No 2-bar reversal shift")
    }

    /// 6. OTC Retail FOMO / Breakout Bait Fade:
    /// Strictly on just-closed candle [t-1]: body > 2.0 * ATR(14) closing within <= 0.25 * ATR(14) of S&R/round level,
    /// confirmed by >= 20% opposing rejection wick or reversal close.
    private static func evalRetailFOMOFade(bars1M: [ClosedBar], symbol: CanonicalSymbol) -> VoterResult {
        let id = OTCStrategyID.retailFOMOFade
        guard bars1M.count >= 30, let cur = bars1M.last else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, isAvailable: false, reason: "Needs 30 1M bars")
        }

        let prior = Array(bars1M.dropLast())
        let atr14 = max(TechnicalIndicators.atr(bars: prior, period: 14), 1e-9)
        guard cur.body > 2.0 * atr14, cur.range > 1e-12 else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No >2.0 ATR exhaustion bar")
        }

        var levels = TechnicalIndicators.clusterSRZones(bars: prior, atr14: atr14, left: 2, right: 2).map(\.level)
        let (minorStep, majorStep) = SymbolNormalizer.roundGridStep(for: symbol, referencePrice: cur.close)
        if minorStep > 0 {
            levels.append((cur.close / minorStep).rounded() * minorStep)
            levels.append((cur.close / majorStep).rounded() * majorStep)
        }

        let nearLevel = levels.contains { abs(cur.close - $0) <= 0.25 * atr14 }
        guard nearLevel else {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "Exhaustion close not near S&R/round level")
        }

        let upperWick = cur.high - max(cur.open, cur.close)
        let lowerWick = min(cur.open, cur.close) - cur.low

        // Giant bullish FOMO bar slamming into resistance with >= 20% upper rejection wick -> fade PUT
        if cur.isBullish && (upperWick / cur.range) >= 0.20 {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .put, reason: "Bullish >2.0 ATR FOMO bait at level -> Fade PUT")
        }
        // Giant bearish panic bar slamming into support with >= 20% lower rejection wick -> fade CALL
        if cur.isBearish && (lowerWick / cur.range) >= 0.20 {
            return VoterResult(id: id.rawValue, displayName: id.displayName, vote: .call, reason: "Bearish >2.0 ATR FOMO bait at level -> Fade CALL")
        }

        return VoterResult(id: id.rawValue, displayName: id.displayName, vote: nil, reason: "No >=20% opposing rejection wick on FOMO bar")
    }
}

// MARK: - Behavioral Execution Gates (Separate from Directional Voters)

public enum SpikeGuardOutcome: Sendable, Equatable {
    case clear
    case softPenalty(amount: Double, detail: String)
    case hardVeto(detail: String)
}

public enum LastSecondSpikeGuard: Sendable {
    /// Active during :50-:59 (Pre-Open Spike Monitor) and :00-:05 (post-spike check).
    /// Measures continuous rolling velocity:
    /// |price_now - price_5s_ago| / max(median(|Δprice_5s|, last 60 windows), 0.05 * ATR(14)).
    public static func evaluate(
        snapshot: MTFMarketSnapshot,
        mode: MarketMode,
        enforceTimingWindow: Bool = true
    ) -> SpikeGuardOutcome {
        let sec = Int(floor(snapshot.evalServerTime)) % 60
        if enforceTimingWindow && !(sec >= 50 || sec <= 5) {
            return .clear
        }

        let ticks = snapshot.recentTicks
        guard ticks.count >= 2, let latest = ticks.last else { return .clear }

        let target5sAgo = latest.serverTimestamp - 5.0
        guard let refTick = ticks.last(where: { $0.serverTimestamp <= target5sAgo }) ?? ticks.first else {
            return .clear
        }
        guard latest.serverTimestamp - refTick.serverTimestamp >= 1.0 else {
            return .clear
        }

        let delta5s = abs(latest.priceDouble - refTick.priceDouble)
        let atr14 = max(TechnicalIndicators.atr(bars: snapshot.bars1M, period: 14), 1e-9)

        // Build up to 60 rolling 5s window deltas from recent ticks
        var windowDeltas: [Double] = []
        for idx in stride(from: ticks.count - 1, through: 1, by: -1) {
            let tEnd = ticks[idx]
            if let tStart = ticks[0..<idx].last(where: { tEnd.serverTimestamp - $0.serverTimestamp >= 4.5 }) {
                windowDeltas.append(abs(tEnd.priceDouble - tStart.priceDouble))
                if windowDeltas.count >= 60 { break }
            }
        }

        let medianDelta: Double
        if !windowDeltas.isEmpty {
            let sorted = windowDeltas.sorted()
            medianDelta = sorted[sorted.count / 2]
        } else {
            medianDelta = 0.0
        }

        let denom = max(medianDelta, 0.05 * atr14)
        let velocityMultiple = delta5s / denom
        let atrMultiple = delta5s / atr14

        let softVel = (mode == .otc) ? 2.0 : 2.5
        let softATR = (mode == .otc) ? 0.7 : 0.9
        let hardVel = (mode == .otc) ? 3.0 : 3.5
        let hardATR = (mode == .otc) ? 1.2 : 1.5

        if velocityMultiple >= hardVel || atrMultiple >= hardATR {
            return .hardVeto(detail: String(
                format: "Late Spike %.1fx vel / %.2f ATR",
                locale: Locale(identifier: "en_US_POSIX"),
                velocityMultiple,
                atrMultiple
            ))
        }
        if velocityMultiple >= softVel || atrMultiple >= softATR {
            return .softPenalty(
                amount: 0.08,
                detail: String(
                    format: "Elevated 5s velocity %.1fx / %.2f ATR",
                    locale: Locale(identifier: "en_US_POSIX"),
                    velocityMultiple,
                    atrMultiple
                )
            )
        }
        return .clear
    }
}

public enum StreakGuardOutcome: Sendable, Equatable {
    case clear
    case softPenalty(amount: Double, detail: String)
    case hardVeto(detail: String)
}

public enum StreakExhaustionGuard: Sendable {
    /// OTC-only, strictly direction-aware (runs in Step 5b AFTER consensusDirection is known).
    /// Only penalizes or vetoes when `consensusDirection == streakDirection`.
    public static func evaluate(
        bars1M: [ClosedBar],
        consensusDirection: TradeDirection
    ) -> StreakGuardOutcome {
        guard bars1M.count >= 20 else { return .clear }
        let atr14 = max(TechnicalIndicators.atr(bars: bars1M, period: 14), 1e-9)
        let dojiThreshold = 0.05 * atr14

        // Non-doji directional sequence
        var nonDojiDirs: [TradeDirection] = []
        nonDojiDirs.reserveCapacity(min(200, bars1M.count))
        for bar in bars1M.suffix(200) {
            if bar.body < dojiThreshold { continue }
            nonDojiDirs.append(bar.close >= bar.open ? .call : .put)
        }

        guard let streakDir = nonDojiDirs.last else { return .clear }

        // Strictly direction-aware: NEVER penalize/veto fading a streak!
        guard streakDir == consensusDirection else {
            return .clear
        }

        var streakLen = 0
        for d in nonDojiDirs.reversed() {
            if d == streakDir { streakLen += 1 } else { break }
        }

        // Z-score = (C - SMA20) / StdDev20
        let closes = bars1M.map(\.close)
        let zScore: Double
        if let mean20 = TechnicalIndicators.sma(values: closes, period: 20),
           let sd20 = TechnicalIndicators.stdDev(values: closes, period: 20),
           sd20 > 1e-12,
           let lastClose = closes.last {
            zScore = (lastClose - mean20) / sd20
        } else {
            zScore = 0.0
        }

        // Laplace-smoothed 1st-order directional persistence over last 200 closed 1m bars (requiring >= 50 transitions)
        var sameTransitions = 0
        let totalTransitions = max(0, nonDojiDirs.count - 1)
        if totalTransitions >= 1 {
            for i in 1..<nonDojiDirs.count where nonDojiDirs[i] == nonDojiDirs[i - 1] {
                sameTransitions += 1
            }
        }
        let persistence: Double? = totalTransitions >= 50
            ? (Double(sameTransitions + 1) / Double(totalTransitions + 2))
            : nil

        let absZ = abs(zScore)
        if streakLen >= 7 || absZ > 2.8 || (persistence != nil && persistence! < 0.35) {
            return .hardVeto(detail: "OTC With-Streak Exhaustion (streak=\(streakLen), |Z|=\(String(format: "%.2f", absZ)))")
        }
        if streakLen >= 5 || absZ > 2.0 {
            return .softPenalty(amount: 0.08, detail: "OTC With-Streak Fatigue (streak=\(streakLen), |Z|=\(String(format: "%.2f", absZ)))")
        }
        return .clear
    }
}

// MARK: - Dynamic Expiry & Opposing S&R Wall Calculator

public enum DynamicExpiryCalculator: Sendable {
    public struct WallResult: Sendable, Equatable {
        public let barsToWall: Double?
        public let recommendedExpirySeconds: Int
        public let hitsWallVeto: Bool
    }

    public static func evaluate(
        snapshot: MTFMarketSnapshot,
        direction: TradeDirection,
        expiryOption: ExpiryOption
    ) -> WallResult {
        let bars = snapshot.bars1M
        let atr14 = TechnicalIndicators.atr(bars: bars, period: 14)
        let tickSize = pow(10.0, -Double(snapshot.symbol.quotedDecimals))
        let denom = max(atr14, tickSize)

        let livePrice = snapshot.latestTick?.priceDouble ?? bars.last?.close ?? 0.0
        let zones = TechnicalIndicators.clusterSRZones(bars: bars, atr14: atr14, left: 2, right: 2)

        // Find nearest confirmed opposing S&R wall strictly ahead of price
        let opposingDistance: Double?
        switch direction {
        case .call:
            opposingDistance = zones
                .map(\.level)
                .filter { $0 > livePrice }
                .min()
                .map { $0 - livePrice }
        case .put:
            opposingDistance = zones
                .map(\.level)
                .filter { $0 < livePrice }
                .max()
                .map { livePrice - $0 }
        }

        // Decay factor in [0.6, 1.0] based on recent momentum efficiency
        let er = QuantMath.computeER10(closes: bars.map(\.close))
        let decayFactor = QuantMath.clamp(0.6 + 0.4 * er, min: 0.6, max: 1.0)

        guard let dist = opposingDistance else {
            let expiry = (expiryOption == .auto) ? 120 : expiryOption.rawValue
            return WallResult(barsToWall: nil, recommendedExpirySeconds: expiry, hitsWallVeto: false)
        }

        let barsToWall = (dist / denom) * decayFactor
        let hitsVeto = barsToWall < 0.5

        let autoExpiry: Int
        if barsToWall < 0.5 {
            autoExpiry = 60
        } else if barsToWall < 1.5 {
            autoExpiry = 60
        } else if barsToWall < 2.5 {
            autoExpiry = 120
        } else if barsToWall < 4.0 {
            autoExpiry = 180
        } else if barsToWall <= 10.0 {
            autoExpiry = 300
        } else {
            autoExpiry = 120
        }

        let finalExpiry = (expiryOption == .auto) ? autoExpiry : expiryOption.rawValue
        return WallResult(barsToWall: barsToWall, recommendedExpirySeconds: finalExpiry, hitsWallVeto: hitsVeto)
    }
}
