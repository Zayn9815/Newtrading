import Foundation

// MARK: - Regime Metrics (Hurst + Anis-Lloyd-Peters, ER_10, CI_14)

public struct RegimeMetrics: Codable, Sendable, Equatable {
    public let hurst: Double
    public let efficiencyRatio10: Double
    public let choppinessIndex14: Double
    public let isChoppyRandom: Bool

    public init(hurst: Double, efficiencyRatio10: Double, choppinessIndex14: Double, isChoppyRandom: Bool) {
        self.hurst = hurst
        self.efficiencyRatio10 = efficiencyRatio10
        self.choppinessIndex14 = choppinessIndex14
        self.isChoppyRandom = isChoppyRandom
    }
}

public enum QuantMath: Sendable {

    // MARK: - Pure-Swift Lanczos Log-Gamma (Deterministic, 15-digit accuracy)

    public static func logGamma(_ z: Double) -> Double {
        let coefficients: [Double] = [
            0.99999999999980993,
            676.5203681218851,
            -1259.1392167224028,
            771.32342877765313,
            -176.61502916214059,
            12.507343278686905,
            -0.13857109526572012,
            9.9843695780195716e-6,
            1.5056327351493116e-7
        ]
        let g = 7.0
        if z < 0.5 {
            return log(Double.pi / sin(Double.pi * z)) - logGamma(1.0 - z)
        }
        let shifted = z - 1.0
        var x = coefficients[0]
        for i in 1..<coefficients.count {
            x += coefficients[i] / (shifted + Double(i))
        }
        let t = shifted + g + 0.5
        return 0.5 * log(2.0 * Double.pi) + (shifted + 0.5) * log(t) - t + log(x)
    }

    // MARK: - Anis-Lloyd-Peters Expected ln(E[R/S]_n)

    public static func anisLloydExpectedLogRS(n: Int) -> Double {
        let nf = Double(n)
        var sumTerm = 0.0
        for r in 1..<n {
            sumTerm += sqrt(Double(n - r) / Double(r))
        }
        return log((nf - 0.5) / nf)
            + logGamma((nf - 1.0) * 0.5)
            - 0.5 * log(Double.pi)
            - logGamma(nf * 0.5)
            + log(max(sumTerm, 1e-15))
    }

    // MARK: - R/S Hurst Exponent (with Anis-Lloyd-Peters correction when N < 150)

    public static func computeHurst(closes: [Double]) -> Double {
        let nBars = closes.count
        guard nBars >= 65 else { return 0.5 }

        var returns: [Double] = []
        returns.reserveCapacity(nBars - 1)
        for i in 1..<nBars {
            let prev = closes[i - 1]
            let curr = closes[i]
            if prev > 0 && curr > 0 {
                returns.append(log(curr / prev))
            } else {
                returns.append(0.0)
            }
        }

        let m = returns.count
        guard m >= 64 else { return 0.5 }

        let baseScales = [8, 12, 16, 24, 32]
        let scales = m >= 128 ? (baseScales + [48, 64]) : baseScales
        let applyAnisLloyd = nBars < 150

        var xs: [Double] = []
        var ys: [Double] = []

        for scale in scales {
            let numBlocks = m / scale
            guard numBlocks >= 2 else { continue }

            var rsValues: [Double] = []
            rsValues.reserveCapacity(numBlocks)

            for b in 0..<numBlocks {
                let start = b * scale
                let slice = returns[start..<(start + scale)]
                let mean = slice.reduce(0.0, +) / Double(scale)

                var cumDev = 0.0
                var minCum = 0.0
                var maxCum = 0.0
                var sumSq = 0.0

                for val in slice {
                    let dev = val - mean
                    cumDev += dev
                    if cumDev < minCum { minCum = cumDev }
                    if cumDev > maxCum { maxCum = cumDev }
                    sumSq += dev * dev
                }

                let stdDev = sqrt(sumSq / Double(scale))
                guard stdDev >= 1e-12 else { continue } // Skip degenerate constant sub-blocks

                let range = maxCum - minCum
                if range > 0 {
                    rsValues.append(range / stdDev)
                }
            }

            guard !rsValues.isEmpty else { continue }
            let meanRS = rsValues.reduce(0.0, +) / Double(rsValues.count)
            guard meanRS > 0 else { continue }

            let x = log(Double(scale))
            let y = applyAnisLloyd
                ? (log(meanRS) - anisLloydExpectedLogRS(n: scale))
                : log(meanRS)
            xs.append(x)
            ys.append(y)
        }

        guard xs.count >= 2 else { return 0.5 }
        let slope = olsSlope(xs: xs, ys: ys)
        let h = applyAnisLloyd ? (0.5 + slope) : slope
        return clamp(h, min: 0.0, max: 1.0)
    }

    // MARK: - Kaufman Efficiency Ratio (ER_10)

    public static func computeER10(closes: [Double]) -> Double {
        let period = 10
        guard closes.count > period else { return 0.0 }
        let startIdx = closes.count - 1 - period
        let netChange = abs(closes[closes.count - 1] - closes[startIdx])
        var pathLength = 0.0
        for i in (startIdx + 1)..<closes.count {
            pathLength += abs(closes[i] - closes[i - 1])
        }
        guard pathLength > 1e-12 else { return 0.0 }
        return clamp(netChange / pathLength, min: 0.0, max: 1.0)
    }

    // MARK: - Choppiness Index (CI_14)

    public static func computeCI14(bars: [ClosedBar]) -> Double {
        let period = 14
        guard bars.count > period else { return 100.0 }
        let startIdx = bars.count - period

        var sumTR = 0.0
        var highestHigh = -Double.greatestFiniteMagnitude
        var lowestLow = Double.greatestFiniteMagnitude

        for i in startIdx..<bars.count {
            let cur = bars[i]
            let prevClose = bars[i - 1].close
            let tr = max(
                cur.high - cur.low,
                max(abs(cur.high - prevClose), abs(cur.low - prevClose))
            )
            sumTR += tr
            if cur.high > highestHigh { highestHigh = cur.high }
            if cur.low < lowestLow { lowestLow = cur.low }
        }

        let span = highestHigh - lowestLow
        guard span > 1e-12, sumTR > 1e-12 else { return 100.0 }

        let ratio = sumTR / span
        let ci = 100.0 * log10(ratio) / log10(Double(period))
        return clamp(ci, min: 0.0, max: 100.0)
    }

    public static func evaluateRegime(bars1M: [ClosedBar]) -> RegimeMetrics {
        let closes = bars1M.map(\.close)
        let h = computeHurst(closes: closes)
        let er = computeER10(closes: closes)
        let ci = computeCI14(bars: bars1M)

        // Hard-veto condition: (0.45 <= H <= 0.55) OR (CI_14 > 61.8 AND ER_10 < 0.25 AND H >= 0.45)
        let isRandomWalk = (h >= 0.45 && h <= 0.55)
        let isExtremeChop = (ci > 61.8 && er < 0.25 && h >= 0.45)
        return RegimeMetrics(
            hurst: h,
            efficiencyRatio10: er,
            choppinessIndex14: ci,
            isChoppyRandom: isRandomWalk || isExtremeChop
        )
    }

    // MARK: - Expected Value & Brier Score

    /// EV = (P_win * R) - (1.0 - P_win) with decimal payout R in (0, 1].
    public static func expectedValue(pWin: Double, payoutRate: Double) -> Double {
        (pWin * payoutRate) - (1.0 - pWin)
    }

    /// Walk-forward Brier Score across decisive trades using frozen `calibratedPWin` recorded at log time.
    public static func brierScore(outcomes: [JournalOutcomeDTO]) -> Double? {
        let decisive = outcomes.filter { $0.outcome.isDecisive }
        guard !decisive.isEmpty else { return nil }
        let sumSq = decisive.reduce(0.0) { acc, item in
            let y = item.outcome == .win ? 1.0 : 0.0
            let diff = item.calibratedPWin - y
            return acc + diff * diff
        }
        return sumSq / Double(decisive.count)
    }

    private static func olsSlope(xs: [Double], ys: [Double]) -> Double {
        let n = Double(xs.count)
        let meanX = xs.reduce(0.0, +) / n
        let meanY = ys.reduce(0.0, +) / n
        var num = 0.0
        var den = 0.0
        for i in 0..<xs.count {
            let dx = xs[i] - meanX
            num += dx * (ys[i] - meanY)
            den += dx * dx
        }
        guard den > 1e-15 else { return 0.0 }
        return num / den
    }

    public static func clamp(_ v: Double, min lo: Double, max hi: Double) -> Double {
        Swift.min(hi, Swift.max(lo, v))
    }
}

// MARK: - Overflow-Safe Platt Calibration (Separate Live & OTC States)

public struct PlattCalibrationState: Codable, Sendable, Equatable {
    public static let priorA: Double = -1.25
    public static let priorB: Double = 0.00
    public static let minA: Double = -6.0
    public static let maxA: Double = -0.25
    public static let lambda: Double = 1.0
    public static let sigma: Double = 1e-12
    public static let minTotalDecisive: Int = 30
    public static let minStrongDecisive: Int = 10

    public let mode: MarketMode
    public let a: Double
    public let b: Double
    public let totalDecisiveUsed: Int
    public let strongDecisiveUsed: Int
    public let isCalibrated: Bool

    public static func dayOnePrior(mode: MarketMode) -> PlattCalibrationState {
        PlattCalibrationState(
            mode: mode,
            a: priorA,
            b: priorB,
            totalDecisiveUsed: 0,
            strongDecisiveUsed: 0,
            isCalibrated: false
        )
    }

    public init(
        mode: MarketMode,
        a: Double,
        b: Double,
        totalDecisiveUsed: Int,
        strongDecisiveUsed: Int,
        isCalibrated: Bool
    ) {
        self.mode = mode
        self.a = a
        self.b = b
        self.totalDecisiveUsed = totalDecisiveUsed
        self.strongDecisiveUsed = strongDecisiveUsed
        self.isCalibrated = isCalibrated
    }

    /// Overflow-safe Platt probability prediction:
    /// f = A * s + B (A < 0); if f >= 0 -> exp(-f) / (1 + exp(-f)), else -> 1 / (1 + exp(f)).
    public func predict(score s: Double) -> Double {
        let clampedScore = QuantMath.clamp(s, min: 0.0, max: 1.0)
        return Self.sigmoid(a * clampedScore + b)
    }

    public static func sigmoid(_ f: Double) -> Double {
        if f >= 0.0 {
            let e = exp(-f)
            return e / (1.0 + e)
        } else {
            let e = exp(f)
            return 1.0 / (1.0 + e)
        }
    }

    /// Overflow-safe negative log-likelihood term for f = A*s + B, y in {0, 1}
    /// where P(y=1) = 1 / (1 + exp(f)).
    /// -y * ln(p) - (1-y) * ln(1-p) = y * f + ln(1 + exp(-f)) when f >= 0,
    /// or (y - 1) * f + ln(1 + exp(f)) when f < 0.
    private static func logLoss(f: Double, y: Double) -> Double {
        if f >= 0.0 {
            return y * f + log(1.0 + exp(-f))
        } else {
            return (y - 1.0) * f + log(1.0 + exp(f))
        }
    }

    /// Regularized recalibration including BOTH `.strong` and `.weak` decisive trades,
    /// triggering once `totalDecisive >= 30 && strongDecisive >= 10` (with >= 1 win & >= 1 loss).
    public static func refit(
        outcomes: [JournalOutcomeDTO],
        mode: MarketMode,
        warmStart: PlattCalibrationState? = nil
    ) -> PlattCalibrationState {
        let modeDecisive = outcomes.filter { $0.mode == mode && $0.outcome.isDecisive }
        let totalDecisive = modeDecisive.count
        let strongDecisive = modeDecisive.filter(\.wasStrong).count
        let wins = modeDecisive.filter { $0.outcome == .win }.count
        let losses = totalDecisive - wins

        guard totalDecisive >= minTotalDecisive,
              strongDecisive >= minStrongDecisive,
              wins >= 1,
              losses >= 1 else {
            return PlattCalibrationState(
                mode: mode,
                a: priorA,
                b: priorB,
                totalDecisiveUsed: totalDecisive,
                strongDecisiveUsed: strongDecisive,
                isCalibrated: false
            )
        }

        let samples: [(s: Double, y: Double)] = modeDecisive.map {
            (QuantMath.clamp($0.rawScore, min: 0.0, max: 1.0), $0.outcome == .win ? 1.0 : 0.0)
        }

        func objective(_ aVal: Double, _ bVal: Double) -> Double {
            var sum = 0.0
            for item in samples {
                sum += logLoss(f: aVal * item.s + bVal, y: item.y)
            }
            let regA = aVal - priorA
            let regB = bVal - priorB
            return sum + 0.5 * lambda * (regA * regA + regB * regB)
        }

        var aCur = warmStart?.a ?? priorA
        var bCur = warmStart?.b ?? priorB
        var fVal = objective(aCur, bCur)

        let maxIter = 100
        let tol = 1e-5

        for _ in 0..<maxIter {
            var gA = lambda * (aCur - priorA)
            var gB = lambda * (bCur - priorB)
            var hAA = lambda + sigma
            var hBB = lambda + sigma
            var hAB = 0.0

            for item in samples {
                let f = aCur * item.s + bCur
                let p = sigmoid(f)
                // d/df logLoss(f, y) = y - p
                let d1 = item.y - p
                // d^2/df^2 logLoss(f, y) = p * (1 - p)
                let d2 = p * (1.0 - p)

                gA += item.s * d1
                gB += d1
                hAA += item.s * item.s * d2
                hBB += d2
                hAB += item.s * d2
            }

            if abs(gA) < tol && abs(gB) < tol {
                break
            }

            let det = hAA * hBB - hAB * hAB
            guard det > 1e-18 else { break }

            // Newton step: delta = -H^-1 * g
            let dA = -(hBB * gA - hAB * gB) / det
            let dB = -(-hAB * gA + hAA * gB) / det
            let gDotD = gA * dA + gB * dB

            // Armijo backtracking line search
            var step = 1.0
            var accepted = false
            while step >= 1e-10 {
                let nextA = aCur + step * dA
                let nextB = bCur + step * dB
                let nextF = objective(nextA, nextB)
                if nextF <= fVal + 1e-4 * step * gDotD {
                    aCur = nextA
                    bCur = nextB
                    fVal = nextF
                    accepted = true
                    break
                }
                step *= 0.5
            }

            if !accepted {
                break
            }
        }

        // Clamp A to [-6.0, -0.25]; if clamped, run up to 20 1D Newton iterations on B
        let clampedA = QuantMath.clamp(aCur, min: minA, max: maxA)
        if abs(clampedA - aCur) > 1e-12 {
            aCur = clampedA
            for _ in 0..<20 {
                var gB = lambda * (bCur - priorB)
                var hBB = lambda + sigma
                for item in samples {
                    let p = sigmoid(aCur * item.s + bCur)
                    gB += item.y - p
                    hBB += p * (1.0 - p)
                }
                if abs(gB) < tol { break }
                let stepB = -gB / hBB
                bCur += stepB
                if abs(stepB) < tol { break }
            }
        }

        return PlattCalibrationState(
            mode: mode,
            a: aCur,
            b: bCur,
            totalDecisiveUsed: totalDecisive,
            strongDecisiveUsed: strongDecisive,
            isCalibrated: true
        )
    }
}
