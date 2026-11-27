import Foundation

// MARK: - Core Market & Signal Enums

public enum MarketMode: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case live = "LIVE"
    case otc = "OTC"

    public var id: String { rawValue }
}

public enum AssetClass: String, Codable, Sendable, CaseIterable, Hashable {
    case forex
    case crypto
    case metal
    case index
    case commodity
}

public enum TradeDirection: String, Codable, Sendable, CaseIterable, Hashable {
    case call = "CALL"
    case put = "PUT"

    public var opposite: TradeDirection {
        self == .call ? .put : .call
    }
}

public enum MTFBias: String, Codable, Sendable, Equatable {
    case call = "CALL"
    case put = "PUT"
    case neutral = "NEUTRAL"

    public var direction: TradeDirection? {
        switch self {
        case .call: return .call
        case .put: return .put
        case .neutral: return nil
        }
    }
}

public enum ExpiryOption: Int, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case auto = 0
    case m1 = 60
    case m2 = 120
    case m3 = 180
    case m5 = 300

    public var id: Int { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "Auto (1m–5m)"
        case .m1: return "1m"
        case .m2: return "2m"
        case .m3: return "3m"
        case .m5: return "5m"
        }
    }
}

public enum NewsKillSwitchMode: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case hardVeto = "Hard Veto"
    case softWarning = "Warning (-0.10)"

    public var id: String { rawValue }
}

public enum RSIPeriodOption: Int, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case p7 = 7
    case p14 = 14

    public var id: Int { rawValue }
    public var displayName: String { "RSI(\(rawValue))" }
}

public enum LiveStrategyID: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case microBOSPullback = "live_micro_bos_pullback"
    case bollingerSqueeze = "live_bollinger_squeeze"
    case rsiDivergence = "live_rsi_divergence"
    case liveSRSweep = "live_sr_sweep"
    case crossVenueSpotLag = "live_cross_venue_spot_lag"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .microBOSPullback: return "Micro-BOS + EMA/VWAP Pullback"
        case .bollingerSqueeze: return "Bollinger Squeeze Breakout"
        case .rsiDivergence: return "RSI Divergence"
        case .liveSRSweep: return "Live S&R + Liquidity Sweep"
        case .crossVenueSpotLag: return "Cross-Venue Spot Lag (Crypto)"
        }
    }

    public var shortName: String {
        switch self {
        case .microBOSPullback: return "Micro-BOS"
        case .bollingerSqueeze: return "BB Squeeze"
        case .rsiDivergence: return "RSI Div"
        case .liveSRSweep: return "S&R Sweep"
        case .crossVenueSpotLag: return "Spot Lag"
        }
    }
}

public enum OTCStrategyID: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case fairValueGap = "otc_fvg"
    case marketStructure = "otc_market_structure"
    case srDynamicRoundNumbers = "otc_sr_round_numbers"
    case otcLiquiditySweep = "otc_liquidity_sweep"
    case momentumMeanReversion = "otc_momentum_rejection"
    case retailFOMOFade = "otc_retail_fomo_fade"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .fairValueGap: return "Fair Value Gaps (FVG)"
        case .marketStructure: return "Market Structure (HH/HL/LH/LL)"
        case .srDynamicRoundNumbers: return "S&R + Dynamic Round Numbers"
        case .otcLiquiditySweep: return "OTC Liquidity Sweep / Wick-Trap"
        case .momentumMeanReversion: return "2-Candle Momentum Rejection"
        case .retailFOMOFade: return "OTC Retail FOMO / Bait Fade"
        }
    }

    public var shortName: String {
        switch self {
        case .fairValueGap: return "FVG"
        case .marketStructure: return "Structure"
        case .srDynamicRoundNumbers: return "S&R Grid"
        case .otcLiquiditySweep: return "Wick-Trap"
        case .momentumMeanReversion: return "2-Bar Rev"
        case .retailFOMOFade: return "FOMO Fade"
        }
    }
}

public enum BehavioralGateID: String, Codable, Sendable, CaseIterable, Hashable, Identifiable {
    case newsKillSwitch = "gate_news_kill_switch"
    case lastSecondSpikeGuard = "gate_last_second_spike"
    case regimeAntiChop = "gate_regime_anti_chop"
    case streakExhaustionGuard = "gate_streak_exhaustion"
    case opposingSRWall = "gate_opposing_sr_wall"
    case mtfAlignmentLock = "gate_mtf_lock"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .newsKillSwitch: return "Economic News Kill-Switch (Live)"
        case .lastSecondSpikeGuard: return "Last-Second Spike Guard"
        case .regimeAntiChop: return "Regime / Anti-Chop Filter (Hurst/CI/ER)"
        case .streakExhaustionGuard: return "OTC Streak Exhaustion Guard"
        case .opposingSRWall: return "Opposing S&R Wall Guard"
        case .mtfAlignmentLock: return "Strict MTF Lock (1M+5M+10M)"
        }
    }
}

// MARK: - Canonical Symbol & Normalizer

public struct CanonicalSymbol: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let rawInput: String
    public let baseCode: String
    public let isOTC: Bool
    public let assetClass: AssetClass
    public let calendarCurrencies: [String]
    public let isUnknownCalendarMapping: Bool
    public let binanceSpotSymbol: String?
    public let quotedDecimals: Int

    public var mode: MarketMode { isOTC ? .otc : .live }

    public var displayName: String {
        let formattedBase: String
        if assetClass == .forex && baseCode.count == 6 {
            let idx = baseCode.index(baseCode.startIndex, offsetBy: 3)
            formattedBase = "\(baseCode[..<idx])/\(baseCode[idx...])"
        } else if (assetClass == .crypto || assetClass == .metal) && baseCode.count == 6 {
            let idx = baseCode.index(baseCode.startIndex, offsetBy: 3)
            formattedBase = "\(baseCode[..<idx])/\(baseCode[idx...])"
        } else {
            formattedBase = baseCode
        }
        return isOTC ? "\(formattedBase) (OTC)" : formattedBase
    }

    public init(
        id: String,
        rawInput: String,
        baseCode: String,
        isOTC: Bool,
        assetClass: AssetClass,
        calendarCurrencies: [String],
        isUnknownCalendarMapping: Bool = false,
        binanceSpotSymbol: String? = nil,
        quotedDecimals: Int
    ) {
        self.id = id
        self.rawInput = rawInput
        self.baseCode = baseCode
        self.isOTC = isOTC
        self.assetClass = assetClass
        self.calendarCurrencies = calendarCurrencies
        self.isUnknownCalendarMapping = isUnknownCalendarMapping
        self.binanceSpotSymbol = binanceSpotSymbol
        self.quotedDecimals = quotedDecimals
    }
}

public enum SymbolNormalizer {
    private static let forexCurrencies: Set<String> = [
        "USD", "EUR", "GBP", "JPY", "CHF", "AUD", "NZD", "CAD",
        "SGD", "HKD", "SEK", "NOK", "MXN", "ZAR", "TRY", "BRL",
        "INR", "CNY", "CNH", "PLN", "DKK", "BDT", "PKR", "PHP",
        "IDR", "NGN", "EGP", "ARS", "COP", "THB", "VND", "KRW"
    ]

    private static let cryptoAllowlist: [String: String] = [
        "BTCUSD": "BTCUSDT",
        "ETHUSD": "ETHUSDT",
        "SOLUSD": "SOLUSDT",
        "XRPUSD": "XRPUSDT",
        "BNBUSD": "BNBUSDT",
        "ADAUSD": "ADAUSDT",
        "DOGEUSD": "DOGEUSDT",
        "LTCUSD": "LTCUSDT",
        "AVAXUSD": "AVAXUSDT",
        "DOTUSD": "DOTUSDT",
        "LINKUSD": "LINKUSDT",
        "MATICUSD": "MATICUSDT",
        "TRXUSD": "TRXUSDT",
        "TONUSD": "TONUSDT",
        "BCHUSD": "BCHUSDT",
        "SHIBUSD": "SHIBUSDT"
    ]

    private static let cryptoPrefixes: Set<String> = [
        "BTC", "ETH", "SOL", "XRP", "BNB", "ADA", "DOGE", "LTC",
        "AVAX", "DOT", "LINK", "MATIC", "TRX", "TON", "BCH", "SHIB", "ARB", "APT", "SUI"
    ]

    private static let metalPrefixes: Set<String> = ["XAU", "XAG", "XPT", "XPD", "GOLD", "SILVER"]

    private static let usIndexOrOilCodes: Set<String> = [
        "US500", "SPX", "SP500", "NAS100", "US100", "NDX", "US30", "DJI", "DOW",
        "US2000", "RUT", "WTI", "USOIL", "UKOIL", "BRENT", "CRUDE", "NGAS"
    ]

    public static func normalize(_ raw: String) -> CanonicalSymbol {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        var upper = trimmed.uppercased()

        var isOTC = false
        let otcPatterns = ["(OTC)", "_OTC", "-OTC", " OTC"]
        for pattern in otcPatterns {
            if upper.contains(pattern) {
                isOTC = true
                upper = upper.replacingOccurrences(of: pattern, with: "")
            }
        }
        if upper.hasSuffix("OTC") && upper.count > 3 {
            isOTC = true
            upper = String(upper.dropLast(3))
        }

        // Strip #, /, -, _, spaces, parentheses
        let strippedScalars = upper.unicodeScalars.filter { scalar in
            CharacterSet.alphanumerics.contains(scalar)
        }
        let baseCode = String(String.UnicodeScalarView(strippedScalars))
        let canonicalId = isOTC ? "\(baseCode)_OTC" : baseCode

        let (assetClass, calendarCurrencies, isUnknown, decimals) = classify(baseCode: baseCode)
        let binanceSpot = isOTC ? nil : cryptoAllowlist[baseCode]

        return CanonicalSymbol(
            id: canonicalId,
            rawInput: raw,
            baseCode: baseCode,
            isOTC: isOTC,
            assetClass: assetClass,
            calendarCurrencies: calendarCurrencies,
            isUnknownCalendarMapping: isUnknown,
            binanceSpotSymbol: binanceSpot,
            quotedDecimals: decimals
        )
    }

    private static func classify(baseCode: String) -> (AssetClass, [String], Bool, Int) {
        // Check metals (e.g. XAUUSD, XAUEUR, XAGUSD, GOLD)
        for prefix in metalPrefixes {
            if baseCode == prefix {
                return (.metal, ["USD"], false, 2)
            }
            if baseCode.hasPrefix(prefix) {
                let quote = String(baseCode.dropFirst(prefix.count))
                if forexCurrencies.contains(quote) {
                    let dec = (prefix == "XAG" || prefix == "SILVER") ? 3 : 2
                    return (.metal, [quote], false, dec)
                }
            }
        }

        // Check crypto pairs (e.g. BTCUSD, ETHUSD, DOGEUSD, BTCUSDT)
        for prefix in cryptoPrefixes {
            if baseCode == prefix {
                return (.crypto, ["USD"], false, 2)
            }
            if baseCode.hasPrefix(prefix) {
                let suffix = String(baseCode.dropFirst(prefix.count))
                if suffix == "USD" || suffix == "USDT" || forexCurrencies.contains(suffix) {
                    let quoteCurrency = suffix == "USDT" ? "USD" : suffix
                    let dec: Int = (prefix == "BTC" || prefix == "ETH" || prefix == "BNB" || prefix == "SOL" || prefix == "BCH") ? 2 : 4
                    return (.crypto, [quoteCurrency], false, dec)
                }
            }
        }

        // Check 6-letter FX
        if baseCode.count == 6 {
            let idx = baseCode.index(baseCode.startIndex, offsetBy: 3)
            let base = String(baseCode[..<idx])
            let quote = String(baseCode[idx...])
            if forexCurrencies.contains(base) && forexCurrencies.contains(quote) {
                let decimals = (quote == "JPY") ? 3 : 5
                return (.forex, [base, quote], false, decimals)
            }
        }

        // Check regional indices
        if baseCode == "GER40" || baseCode == "GER30" || baseCode == "DAX" || baseCode == "DE40" || baseCode == "EU50" {
            return (.index, ["EUR"], false, 2)
        }
        if baseCode == "UK100" || baseCode == "FTSE" || baseCode == "FTSE100" {
            return (.index, ["GBP"], false, 2)
        }
        if baseCode == "JP225" || baseCode == "NIKKEI" || baseCode == "JPN225" {
            return (.index, ["JPY"], false, 2)
        }
        if usIndexOrOilCodes.contains(baseCode) {
            let cls: AssetClass = (baseCode.contains("OIL") || baseCode == "WTI" || baseCode == "BRENT" || baseCode == "CRUDE" || baseCode == "NGAS") ? .commodity : .index
            return (cls, ["USD"], false, 2)
        }

        // Unknown symbol fallback
        return (.commodity, ["USD"], true, 4)
    }

    /// Explicit dynamic round number grid step table for OTC S&R + Round Numbers.
    public static func roundGridStep(for symbol: CanonicalSymbol, referencePrice: Double) -> (minor: Double, major: Double) {
        switch symbol.assetClass {
        case .forex:
            if symbol.baseCode.hasSuffix("JPY") {
                return (0.10, 0.50)
            }
            return (0.0010, 0.0050)
        case .metal, .commodity:
            return (1.0, 5.0)
        case .crypto, .index:
            let price = max(referencePrice, 1e-6)
            let rawMinor = price * 0.0025 // ~0.25%
            let minor = snapToNiceStep(rawMinor)
            let major = snapToNiceStep(minor * 2.5)
            return (minor, max(major, minor * 2.0))
        }
    }

    private static func snapToNiceStep(_ value: Double) -> Double {
        guard value > 0, value.isFinite else { return 1.0 }
        let exp10 = floor(log10(value))
        let scale = pow(10.0, exp10)
        let norm = value / scale
        let snapped: Double
        if norm < 1.5 {
            snapped = 1.0
        } else if norm < 3.5 {
            snapped = 2.5
        } else if norm < 7.5 {
            snapped = 5.0
        } else {
            snapped = 10.0
        }
        return snapped * scale
    }
}

// MARK: - Engine Configuration Snapshot

public struct EngineConfigSnapshot: Codable, Sendable, Equatable {
    public var otcMinAlignment: Int
    public var liveCryptoMinAlignment: Int
    public var liveForexMinAlignment: Int
    public var minPayoutPercent: Int
    public var minConfidencePercent: Int
    public var minEVFloor: Double
    public var newsWindowMinutes: Int
    public var newsKillSwitchMode: NewsKillSwitchMode
    public var failClosedCalendar: Bool
    public var expiryOption: ExpiryOption
    public var mtfLockEnabled: Bool
    public var rsiPeriod: RSIPeriodOption
    public var enabledLiveStrategies: Set<LiveStrategyID>
    public var enabledOTCStrategies: Set<OTCStrategyID>
    public var enabledGates: Set<BehavioralGateID>
    public var manualPayoutPercent: Int
    public var customRSSFeeds: [String]

    public static let `default` = EngineConfigSnapshot()

    public init(
        otcMinAlignment: Int = 2,
        liveCryptoMinAlignment: Int = 2,
        liveForexMinAlignment: Int = 2,
        minPayoutPercent: Int = 80,
        minConfidencePercent: Int = 65,
        minEVFloor: Double = 0.02,
        newsWindowMinutes: Int = 20,
        newsKillSwitchMode: NewsKillSwitchMode = .hardVeto,
        failClosedCalendar: Bool = false,
        expiryOption: ExpiryOption = .auto,
        mtfLockEnabled: Bool = false,
        rsiPeriod: RSIPeriodOption = .p14,
        enabledLiveStrategies: Set<LiveStrategyID> = Set(LiveStrategyID.allCases),
        enabledOTCStrategies: Set<OTCStrategyID> = Set(OTCStrategyID.allCases),
        enabledGates: Set<BehavioralGateID> = [
            .newsKillSwitch,
            .lastSecondSpikeGuard,
            .regimeAntiChop,
            .streakExhaustionGuard,
            .opposingSRWall
        ],
        manualPayoutPercent: Int = 85,
        customRSSFeeds: [String] = []
    ) {
        self.otcMinAlignment = max(1, otcMinAlignment)
        self.liveCryptoMinAlignment = max(1, liveCryptoMinAlignment)
        self.liveForexMinAlignment = max(1, liveForexMinAlignment)
        self.minPayoutPercent = min(95, max(50, minPayoutPercent))
        self.minConfidencePercent = min(95, max(50, minConfidencePercent))
        self.minEVFloor = minEVFloor
        self.newsWindowMinutes = newsWindowMinutes
        self.newsKillSwitchMode = newsKillSwitchMode
        self.failClosedCalendar = failClosedCalendar
        self.expiryOption = expiryOption
        self.mtfLockEnabled = mtfLockEnabled
        self.rsiPeriod = rsiPeriod
        self.enabledLiveStrategies = enabledLiveStrategies
        self.enabledOTCStrategies = enabledOTCStrategies
        self.enabledGates = enabledGates
        self.manualPayoutPercent = min(95, max(50, manualPayoutPercent))
        self.customRSSFeeds = customRSSFeeds
    }

    public func minAlignment(for symbol: CanonicalSymbol) -> Int {
        if symbol.isOTC { return otcMinAlignment }
        if symbol.assetClass == .crypto { return liveCryptoMinAlignment }
        return liveForexMinAlignment
    }

    public func isGateEnabled(_ gate: BehavioralGateID) -> Bool {
        if gate == .mtfAlignmentLock {
            return mtfLockEnabled || enabledGates.contains(.mtfAlignmentLock)
        }
        return enabledGates.contains(gate)
    }

    /// Deterministic FNV-1a 64-bit hex hash stable across launches.
    public var configSnapshotHash: String {
        var components: [String] = [
            "otcMin=\(otcMinAlignment)",
            "lcMin=\(liveCryptoMinAlignment)",
            "lfMin=\(liveForexMinAlignment)",
            "pay=\(minPayoutPercent)",
            "conf=\(minConfidencePercent)",
            "ev=\(String(format: "%.4f", locale: Locale(identifier: "en_US_POSIX"), minEVFloor))",
            "nw=\(newsWindowMinutes)",
            "nm=\(newsKillSwitchMode.rawValue)",
            "fc=\(failClosedCalendar)",
            "exp=\(expiryOption.rawValue)",
            "mtf=\(mtfLockEnabled)",
            "rsi=\(rsiPeriod.rawValue)",
            "mpay=\(manualPayoutPercent)",
            "live=" + enabledLiveStrategies.map(\.rawValue).sorted().joined(separator: ","),
            "otc=" + enabledOTCStrategies.map(\.rawValue).sorted().joined(separator: ","),
            "gates=" + enabledGates.map(\.rawValue).sorted().joined(separator: ",")
        ]
        components.append("rss=" + customRSSFeeds.joined(separator: ","))
        let canonical = components.joined(separator: "|")
        var hash: UInt64 = 14695981039346656037
        for byte in canonical.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
    }
}

// MARK: - Per-Symbol Payout Resolver

public enum PayoutSource: String, Codable, Sendable, Equatable {
    case webSocket = "WS"
    case dom = "DOM"
    case manualEstimate = "Manual Est."
}

public struct PayoutQuote: Codable, Sendable, Equatable {
    public let canonicalSymbolId: String
    public let expirySeconds: Int
    /// Decimal payout rate in 0.0...1.0 (e.g. 0.85 = 85%).
    public let rate: Double
    public let isOpen: Bool
    public let source: PayoutSource
    public let updatedAtMonotonicNs: UInt64
    public let updatedAtWall: Date

    public init(
        canonicalSymbolId: String,
        expirySeconds: Int,
        rate: Double,
        isOpen: Bool = true,
        source: PayoutSource,
        updatedAtMonotonicNs: UInt64,
        updatedAtWall: Date = Date()
    ) {
        self.canonicalSymbolId = canonicalSymbolId
        self.expirySeconds = expirySeconds
        self.rate = max(0.0, min(1.0, rate))
        self.isOpen = isOpen
        self.source = source
        self.updatedAtMonotonicNs = updatedAtMonotonicNs
        self.updatedAtWall = updatedAtWall
    }
}

public struct PayoutResolution: Codable, Sendable, Equatable {
    public let rate: Double
    public let isOpen: Bool
    public let source: PayoutSource
    public let isEstimated: Bool

    public var percentInt: Int { Int((rate * 100.0).rounded()) }

    public init(rate: Double, isOpen: Bool, source: PayoutSource, isEstimated: Bool) {
        self.rate = rate
        self.isOpen = isOpen
        self.source = source
        self.isEstimated = isEstimated
    }
}

public struct PayoutResolver: Sendable {
    private struct Key: Hashable, Sendable {
        let symbolId: String
        let expirySeconds: Int
    }

    public static let ttlNanoseconds: UInt64 = 10_000_000_000 // 10 seconds

    private var wsQuotes: [Key: PayoutQuote] = [:]
    private var domQuotes: [Key: PayoutQuote] = [:]

    public init() {}

    public mutating func update(_ quote: PayoutQuote) {
        let key = Key(symbolId: quote.canonicalSymbolId, expirySeconds: quote.expirySeconds)
        switch quote.source {
        case .webSocket:
            wsQuotes[key] = quote
        case .dom:
            domQuotes[key] = quote
        case .manualEstimate:
            break
        }
    }

    public mutating func clearDOMPayouts() {
        domQuotes.removeAll()
    }

    public mutating func resetAll() {
        wsQuotes.removeAll()
        domQuotes.removeAll()
    }

    /// Priority: (1) WS -> (2) DOM -> (3) Manual Override (default 85% Est.).
    /// If WS or DOM reports 0% or isOpen == false, NEVER falls back to manual estimate.
    public func resolve(
        symbolId: String,
        expirySeconds: Int,
        monotonicNowNs: UInt64,
        manualEstimateRate: Double = 0.85
    ) -> PayoutResolution {
        if let ws = latestValidQuote(in: wsQuotes, symbolId: symbolId, expirySeconds: expirySeconds, nowNs: monotonicNowNs) {
            if !ws.isOpen || ws.rate <= 0.0 {
                return PayoutResolution(rate: 0.0, isOpen: false, source: .webSocket, isEstimated: false)
            }
            return PayoutResolution(rate: ws.rate, isOpen: true, source: .webSocket, isEstimated: false)
        }

        if let dom = latestValidQuote(in: domQuotes, symbolId: symbolId, expirySeconds: expirySeconds, nowNs: monotonicNowNs) {
            if !dom.isOpen || dom.rate <= 0.0 {
                return PayoutResolution(rate: 0.0, isOpen: false, source: .dom, isEstimated: false)
            }
            return PayoutResolution(rate: dom.rate, isOpen: true, source: .dom, isEstimated: false)
        }

        let clampedManual = max(0.50, min(0.95, manualEstimateRate))
        return PayoutResolution(rate: clampedManual, isOpen: true, source: .manualEstimate, isEstimated: true)
    }

    private func latestValidQuote(
        in map: [Key: PayoutQuote],
        symbolId: String,
        expirySeconds: Int,
        nowNs: UInt64
    ) -> PayoutQuote? {
        let exactKey = Key(symbolId: symbolId, expirySeconds: expirySeconds)
        if let q = map[exactKey], isFresh(q, nowNs: nowNs) {
            return q
        }
        // Fallback to expiry 0 (generic pair payout) if present
        let genericKey = Key(symbolId: symbolId, expirySeconds: 0)
        if let q = map[genericKey], isFresh(q, nowNs: nowNs) {
            return q
        }
        return nil
    }

    private func isFresh(_ quote: PayoutQuote, nowNs: UInt64) -> Bool {
        guard nowNs >= quote.updatedAtMonotonicNs else { return true }
        return (nowNs - quote.updatedAtMonotonicNs) <= Self.ttlNanoseconds
    }
}

// MARK: - Verdicts, Traces, Journal DTOs & Forensic Sink

public enum SignalVerdict: Codable, Sendable, Equatable {
    case strong(TradeDirection)
    case weak(TradeDirection, reasons: [String])
    case noTrade(reasons: [String])

    public var direction: TradeDirection? {
        switch self {
        case .strong(let d), .weak(let d, _): return d
        case .noTrade: return nil
        }
    }

    public var isStrong: Bool {
        if case .strong = self { return true }
        return false
    }

    public var isWeak: Bool {
        if case .weak = self { return true }
        return false
    }

    public var isNoTrade: Bool {
        if case .noTrade = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .strong(let dir): return "STRONG \(dir.rawValue)"
        case .weak(let dir, _): return "WEAK \(dir.rawValue)"
        case .noTrade: return "NO TRADE"
        }
    }
}

public struct VoterResult: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let displayName: String
    public let vote: TradeDirection?
    public let isAvailable: Bool
    public let weight: Double
    public let reason: String

    public init(
        id: String,
        displayName: String,
        vote: TradeDirection?,
        isAvailable: Bool = true,
        weight: Double = 1.0,
        reason: String
    ) {
        self.id = id
        self.displayName = displayName
        self.vote = vote
        self.isAvailable = isAvailable
        self.weight = weight
        self.reason = reason
    }
}

public struct SoftPenalty: Codable, Sendable, Equatable {
    public let name: String
    public let amount: Double
    public let detail: String

    public init(name: String, amount: Double, detail: String) {
        self.name = name
        self.amount = amount
        self.detail = detail
    }
}

public enum FeedFreshnessTier: Codable, Sendable, Equatable {
    case fresh
    case quietDelayed(pairAgeSeconds: Double)
    case stale(reason: String)

    public var isStale: Bool {
        if case .stale = self { return true }
        return false
    }

    public var badgeText: String {
        switch self {
        case .fresh: return "Fresh"
        case .quietDelayed(let age): return String(format: "Quiet %.0fs", age)
        case .stale(let reason): return "Stale: \(reason)"
        }
    }
}

public enum WarmupTier: Codable, Sendable, Equatable {
    case warmingUp(bars1m: Int)
    case partial1M5M(bars1m: Int, bars10m: Int)
    case fullMTF(bars1m: Int, bars5m: Int, bars10m: Int)

    public var label: String {
        switch self {
        case .warmingUp(let b1): return "Warming Up (\(b1)/65 1M)"
        case .partial1M5M(let b1, let b10): return "1M+5M Ready (10M \(b10)/15 · \(b1) 1M)"
        case .fullMTF(let b1, let b5, let b10): return "Full MTF (\(b1)/\(b5)/\(b10))"
        }
    }
}

public struct SignalDecisionTrace: Codable, Sendable, Equatable {
    public let symbolId: String
    public let displayName: String
    public let mode: MarketMode
    public let evaluatedAtWall: Date
    public let evalServerTime: TimeInterval
    public let verdict: SignalVerdict
    public let consensusDirection: TradeDirection?
    public let recommendedExpirySeconds: Int
    public let quotexExpirySeconds: Int?
    public let rawScore: Double
    public let calibratedPWin: Double
    public let payoutRate: Double
    public let payoutSource: PayoutSource
    public let payoutIsEstimated: Bool
    public let expectedValue: Double
    public let alignedCount: Int
    public let opposingCount: Int
    public let applicableEnabledCount: Int
    public let agreementRatio: Double
    public let hurst: Double?
    public let efficiencyRatio10: Double?
    public let choppinessIndex14: Double?
    public let barsToWall: Double?
    public let bias1M: MTFBias
    public let bias5M: MTFBias
    public let bias10M: MTFBias
    public let voterResults: [VoterResult]
    public let softPenalties: [SoftPenalty]
    public let hardVetoes: [String]
    public let contextBadges: [String]
    public let warmupTier: WarmupTier
    public let freshnessTier: FeedFreshnessTier
    public let configSnapshotHash: String

    public init(
        symbolId: String,
        displayName: String,
        mode: MarketMode,
        evaluatedAtWall: Date,
        evalServerTime: TimeInterval,
        verdict: SignalVerdict,
        consensusDirection: TradeDirection?,
        recommendedExpirySeconds: Int,
        quotexExpirySeconds: Int?,
        rawScore: Double,
        calibratedPWin: Double,
        payoutRate: Double,
        payoutSource: PayoutSource,
        payoutIsEstimated: Bool,
        expectedValue: Double,
        alignedCount: Int,
        opposingCount: Int,
        applicableEnabledCount: Int,
        agreementRatio: Double,
        hurst: Double?,
        efficiencyRatio10: Double?,
        choppinessIndex14: Double?,
        barsToWall: Double?,
        bias1M: MTFBias,
        bias5M: MTFBias,
        bias10M: MTFBias,
        voterResults: [VoterResult],
        softPenalties: [SoftPenalty],
        hardVetoes: [String],
        contextBadges: [String],
        warmupTier: WarmupTier,
        freshnessTier: FeedFreshnessTier,
        configSnapshotHash: String
    ) {
        self.symbolId = symbolId
        self.displayName = displayName
        self.mode = mode
        self.evaluatedAtWall = evaluatedAtWall
        self.evalServerTime = evalServerTime
        self.verdict = verdict
        self.consensusDirection = consensusDirection
        self.recommendedExpirySeconds = recommendedExpirySeconds
        self.quotexExpirySeconds = quotexExpirySeconds
        self.rawScore = rawScore
        self.calibratedPWin = calibratedPWin
        self.payoutRate = payoutRate
        self.payoutSource = payoutSource
        self.payoutIsEstimated = payoutIsEstimated
        self.expectedValue = expectedValue
        self.alignedCount = alignedCount
        self.opposingCount = opposingCount
        self.applicableEnabledCount = applicableEnabledCount
        self.agreementRatio = agreementRatio
        self.hurst = hurst
        self.efficiencyRatio10 = efficiencyRatio10
        self.choppinessIndex14 = choppinessIndex14
        self.barsToWall = barsToWall
        self.bias1M = bias1M
        self.bias5M = bias5M
        self.bias10M = bias10M
        self.voterResults = voterResults
        self.softPenalties = softPenalties
        self.hardVetoes = hardVetoes
        self.contextBadges = contextBadges
        self.warmupTier = warmupTier
        self.freshnessTier = freshnessTier
        self.configSnapshotHash = configSnapshotHash
    }
}

public enum JournalOutcomeKind: String, Codable, Sendable, CaseIterable {
    case scheduledAwaitingOpen = "SCHEDULED"
    case activeInTrade = "ACTIVE"
    case win = "WIN"
    case loss = "LOSS"
    case tie = "TIE"
    case unverified = "UNVERIFIED"
    case abortedPreOpen = "ABORTED_PRE_OPEN"

    public var isDecisive: Bool {
        self == .win || self == .loss
    }
}

public struct JournalOutcomeDTO: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let symbolId: String
    public let mode: MarketMode
    public let wasStrong: Bool
    public let rawScore: Double
    public let calibratedPWin: Double
    public let payoutRate: Double
    public let outcome: JournalOutcomeKind
    public let alignedStrategyIDs: [String]
    public let loggedAt: Date

    public init(
        id: UUID = UUID(),
        symbolId: String = "EURUSD",
        mode: MarketMode,
        wasStrong: Bool,
        rawScore: Double,
        calibratedPWin: Double,
        payoutRate: Double,
        outcome: JournalOutcomeKind,
        alignedStrategyIDs: [String] = [],
        loggedAt: Date = Date()
    ) {
        self.id = id
        self.symbolId = symbolId
        self.mode = mode
        self.wasStrong = wasStrong
        self.rawScore = rawScore
        self.calibratedPWin = calibratedPWin
        self.payoutRate = payoutRate
        self.outcome = outcome
        self.alignedStrategyIDs = alignedStrategyIDs
        self.loggedAt = loggedAt
    }
}

// MARK: - Forensic Log Sink Protocol

public enum ForensicLogLevel: String, Codable, Sendable, CaseIterable, Comparable {
    case debug = "DEBUG"
    case info = "INFO"
    case warn = "WARN"
    case error = "ERROR"
    case critical = "CRITICAL"

    private var rank: Int {
        switch self {
        case .debug: return 0
        case .info: return 1
        case .warn: return 2
        case .error: return 3
        case .critical: return 4
        }
    }

    public static func < (lhs: ForensicLogLevel, rhs: ForensicLogLevel) -> Bool {
        lhs.rank < rhs.rank
    }
}

public protocol ForensicLogSink: Sendable {
    func log(
        level: ForensicLogLevel,
        subsystem: String,
        message: String,
        metadata: [String: String],
        fileID: String,
        function: String,
        line: Int
    )
}

// MARK: - Decimal to Integer Pips Helper

public enum PipMath {
    /// Converts a Decimal price directly into pair-specific Int64 integer pips (10^quotedDecimals)
    /// avoiding binary floating-point drift.
    public static func toIntegerPips(_ price: Decimal, decimals: Int) -> Int64 {
        let clamped = max(0, min(8, decimals))
        var scale = Decimal(1)
        for _ in 0..<clamped {
            scale *= 10
        }
        var scaled = price * scale
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        return NSDecimalNumber(decimal: rounded).int64Value
    }

    public static func gradeDirection(
        direction: TradeDirection,
        entryPips: Int64,
        exitPips: Int64
    ) -> JournalOutcomeKind {
        if exitPips == entryPips {
            return .tie
        }
        switch direction {
        case .call:
            return exitPips > entryPips ? .win : .loss
        case .put:
            return exitPips < entryPips ? .win : .loss
        }
    }
}
