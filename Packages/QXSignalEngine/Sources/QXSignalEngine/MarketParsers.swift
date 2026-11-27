import Foundation

// MARK: - ForexFactory Economic Calendar Models & Parser

public struct EconomicEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(country)|\(title)|\(Int(date.timeIntervalSince1970))" }
    public let title: String
    public let country: String
    public let date: Date
    public let impact: String
    public let forecast: String?
    public let previous: String?

    public init(
        title: String,
        country: String,
        date: Date,
        impact: String,
        forecast: String? = nil,
        previous: String? = nil
    ) {
        self.title = title
        self.country = country
        self.date = date
        self.impact = impact
        self.forecast = forecast
        self.previous = previous
    }
}

public enum CalendarShieldStatus: Codable, Sendable, Equatable {
    case clear
    case mediumWarning(eventTitle: String, minutesAway: Int)
    case highSoftWarning(eventTitle: String, minutesAway: Int)
    case highHardVeto(eventTitle: String, minutesAway: Int)
    case bankHolidayWarning(eventTitle: String)
    case unverified(reason: String)

    public var isHardVeto: Bool {
        if case .highHardVeto = self { return true }
        return false
    }

    public var softPenaltyAmount: Double {
        if case .highSoftWarning = self { return 0.10 }
        return 0.0
    }

    public var badgeText: String? {
        switch self {
        case .clear: return nil
        case .mediumWarning(let title, let mins): return "Med News (\(mins)m): \(title)"
        case .highSoftWarning(let title, let mins): return "High News Warn (\(mins)m): \(title)"
        case .highHardVeto(let title, let mins): return "NEWS VETO (\(mins)m): \(title)"
        case .bankHolidayWarning(let title): return "Bank Holiday: \(title)"
        case .unverified(let reason): return "Calendar Unverified (\(reason))"
        }
    }
}

public enum ForexFactoryParser: Sendable {
    private struct RawFFItem: Decodable {
        let title: String
        let country: String
        let date: String
        let impact: String
        let forecast: String?
        let previous: String?
    }

    /// Rejects HTML / non-JSON payloads and parses ForexFactory JSON with two-pass ISO-8601 date decoding.
    public static func parse(data: Data) throws -> [EconomicEvent] {
        guard let trimmedPrefix = String(data: data.prefix(64), encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              trimmedPrefix.hasPrefix("[") else {
            throw NSError(
                domain: "ForexFactoryParser",
                code: 1001,
                userInfo: [NSLocalizedDescriptionKey: "Non-JSON or HTML response received from ForexFactory"]
            )
        }

        let rawItems = try JSONDecoder().decode([RawFFItem].self, from: data)
        var events: [EconomicEvent] = []
        events.reserveCapacity(rawItems.count)

        for item in rawItems {
            guard let parsedDate = parseISO8601TwoPass(item.date) else { continue }
            events.append(EconomicEvent(
                title: item.title,
                country: item.country.uppercased(),
                date: parsedDate,
                impact: item.impact,
                forecast: item.forecast,
                previous: item.previous
            ))
        }
        return events
    }

    /// Cache key anchored strictly at Sunday 00:00 America/New_York.
    public static func forexTradingWeekKey(for date: Date) -> String {
        guard let nyTZ = TimeZone(identifier: "America/New_York") else {
            return "week_fallback"
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = nyTZ
        cal.firstWeekday = 1 // Sunday
        let comps = cal.dateComponents([.yearForWeekOfYear, .weekOfYear], from: date)
        let year = comps.yearForWeekOfYear ?? 1970
        let week = comps.weekOfYear ?? 1
        return String(format: "%04d-W%02d-NY", locale: Locale(identifier: "en_US_POSIX"), year, week)
    }

    public static func evaluateShield(
        events: [EconomicEvent],
        symbol: CanonicalSymbol,
        now: Date,
        windowMinutes: Int = 20,
        mode: NewsKillSwitchMode = .hardVeto
    ) -> CalendarShieldStatus {
        guard !symbol.isOTC else { return .clear }

        let relevantCurrencies = Set(symbol.calendarCurrencies.map { $0.uppercased() })
        let windowSeconds = Double(max(5, windowMinutes)) * 60.0
        let mediumWindowSeconds = 10.0 * 60.0

        var nyCal = Calendar(identifier: .gregorian)
        nyCal.timeZone = TimeZone(identifier: "America/New_York") ?? TimeZone.gmt

        var holidayMatch: String?
        var mediumMatch: (String, Int)?

        for event in events {
            let countryUpper = event.country.uppercased()
            let matchesCurrency = (countryUpper == "ALL") || relevantCurrencies.contains(countryUpper)
            guard matchesCurrency else { continue }

            let impactLower = event.impact.lowercased()
            if impactLower == "holiday" {
                if nyCal.isDate(event.date, inSameDayAs: now) {
                    holidayMatch = event.title
                }
                continue
            }

            let delta = abs(event.date.timeIntervalSince(now))
            let minsAway = Int((delta / 60.0).rounded())

            if impactLower == "high" && delta <= windowSeconds {
                switch mode {
                case .hardVeto:
                    return .highHardVeto(eventTitle: event.title, minutesAway: minsAway)
                case .softWarning:
                    return .highSoftWarning(eventTitle: event.title, minutesAway: minsAway)
                }
            }

            if impactLower == "medium" && delta <= mediumWindowSeconds && mediumMatch == nil {
                mediumMatch = (event.title, minsAway)
            }
        }

        if let (title, mins) = mediumMatch {
            return .mediumWarning(eventTitle: title, minutesAway: mins)
        }
        if let holiday = holidayMatch {
            return .bankHolidayWarning(eventTitle: holiday)
        }
        return .clear
    }

    public static func parseISO8601TwoPass(_ value: String) -> Date? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: trimmed) { return d }

        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        if let d = f2.date(from: trimmed) { return d }

        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.gmt
        for pattern in [
            "yyyy-MM-dd'T'HH:mm:ssXXXXX",
            "yyyy-MM-dd'T'HH:mm:ss.SSSXXXXX",
            "yyyy-MM-dd HH:mm:ss"
        ] {
            df.dateFormat = pattern
            if let d = df.date(from: trimmed) { return d }
        }
        return nil
    }
}

// MARK: - RSS / Atom Headline Parser (Non-Actor Synchronous XMLParserDelegate)

public struct RSSHeadline: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(source)|\(title)|\(Int(publishedAt.timeIntervalSince1970))" }
    public let title: String
    public let source: String
    public let publishedAt: Date
    public let isFreshForSentiment: Bool
    public let isFreshForVolatility: Bool

    public init(
        title: String,
        source: String,
        publishedAt: Date,
        isFreshForSentiment: Bool,
        isFreshForVolatility: Bool
    ) {
        self.title = title
        self.source = source
        self.publishedAt = publishedAt
        self.isFreshForSentiment = isFreshForSentiment
        self.isFreshForVolatility = isFreshForVolatility
    }
}

public enum RSSFeedParser: Sendable {
    public static let defaultFeedURLs: [String] = [
        "https://investinglive.com/rss/",
        "https://www.coindesk.com/arc/outboundfeeds/rss/?outputType=xml",
        "https://search.cnbc.com/rs/search/combinedcms/view.xml?partnerId=wrss01&id=10000664",
        "https://feeds.marketwatch.com/marketwatch/topstories"
    ]

    /// Instantiates a fresh local non-actor `XMLParserDelegate` synchronously and returns `[RSSHeadline]: Sendable`.
    public static func parse(data: Data, sourceName: String, now: Date = Date()) -> [RSSHeadline] {
        guard let prefix = String(data: data.prefix(256), encoding: .utf8)?.lowercased() else {
            return []
        }
        // Reject HTML error pages cleanly
        if prefix.contains("<!doctype html") || prefix.contains("<html") {
            return []
        }
        guard prefix.contains("<rss") || prefix.contains("<feed") || prefix.contains("<?xml") else {
            return []
        }

        let delegate = LocalRSSXMLDelegate(sourceName: sourceName, now: now)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        _ = parser.parse()
        return delegate.headlines
    }

    public static func parseHeadlineDate(_ raw: String) -> Date? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let iso = ForexFactoryParser.parseISO8601TwoPass(trimmed) {
            return iso
        }
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.timeZone = TimeZone.gmt
        let rfc2822Formats = [
            "EEE, dd MMM yyyy HH:mm:ss Z",
            "EEE, d MMM yyyy HH:mm:ss Z",
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEE, d MMM yyyy HH:mm:ss zzz",
            "dd MMM yyyy HH:mm:ss Z",
            "yyyy-MM-dd'T'HH:mm:ssZ"
        ]
        for fmt in rfc2822Formats {
            df.dateFormat = fmt
            if let d = df.date(from: trimmed) {
                return d
            }
        }
        return nil
    }
}

private final class LocalRSSXMLDelegate: NSObject, XMLParserDelegate {
    private let sourceName: String
    private let now: Date
    private(set) var headlines: [RSSHeadline] = []

    private var insideEntry = false
    private var currentElement = ""
    private var currentTitle = ""
    private var currentDate = ""

    init(sourceName: String, now: Date) {
        self.sourceName = sourceName
        self.now = now
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        let lower = elementName.lowercased()
        currentElement = lower
        if lower == "item" || lower == "entry" {
            insideEntry = true
            currentTitle = ""
            currentDate = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard insideEntry else { return }
        switch currentElement {
        case "title":
            currentTitle += string
        case "pubdate", "published", "updated", "dc:date":
            currentDate += string
        default:
            break
        }
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let lower = elementName.lowercased()
        if lower == "item" || lower == "entry" {
            insideEntry = false
            let cleanTitle = currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanTitle.isEmpty, let pubDate = RSSFeedParser.parseHeadlineDate(currentDate) {
                let ageSeconds = now.timeIntervalSince(pubDate)
                // Discard >60m volatility headlines (and future glitches > 5m)
                if ageSeconds >= -300 && ageSeconds <= 3600 {
                    headlines.append(RSSHeadline(
                        title: cleanTitle,
                        source: sourceName,
                        publishedAt: pubDate,
                        isFreshForSentiment: ageSeconds <= 1800,
                        isFreshForVolatility: ageSeconds <= 3600
                    ))
                }
            }
        }
        currentElement = ""
    }
}

// MARK: - Binance 1s Klines Decodable (unkeyedContainer) & Cross-Venue Spot Lag

public struct BinanceKline: Decodable, Sendable, Equatable {
    public let openTimeMs: Int64
    public let open: Double
    public let high: Double
    public let low: Double
    public let close: Double
    public let volume: Double
    public let closeTimeMs: Int64

    public var openTimeSeconds: TimeInterval { Double(openTimeMs) / 1000.0 }
    public var closeTimeSeconds: TimeInterval { Double(closeTimeMs) / 1000.0 }

    public init(
        openTimeMs: Int64,
        open: Double,
        high: Double,
        low: Double,
        close: Double,
        volume: Double,
        closeTimeMs: Int64
    ) {
        self.openTimeMs = openTimeMs
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.volume = volume
        self.closeTimeMs = closeTimeMs
    }

    public init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        let openMs = try container.decode(Int64.self)
        let openStr = try container.decode(String.self)
        let highStr = try container.decode(String.self)
        let lowStr = try container.decode(String.self)
        let closeStr = try container.decode(String.self)
        let volStr = try container.decode(String.self)
        let closeMs = try container.decode(Int64.self)

        guard let o = Double(openStr),
              let h = Double(highStr),
              let l = Double(lowStr),
              let c = Double(closeStr),
              let v = Double(volStr) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid numeric string in Binance kline tuple"
            )
        }

        self.openTimeMs = openMs
        self.open = o
        self.high = h
        self.low = l
        self.close = c
        self.volume = v
        self.closeTimeMs = closeMs
    }
}

public struct SpotLagSnapshot: Sendable, Equatable {
    public let symbolId: String
    public let klines: [BinanceKline]
    public let httpDate: Date?
    public let fetchedAtMonotonicNs: UInt64

    public init(symbolId: String, klines: [BinanceKline], httpDate: Date?, fetchedAtMonotonicNs: UInt64) {
        self.symbolId = symbolId
        self.klines = klines
        self.httpDate = httpDate
        self.fetchedAtMonotonicNs = fetchedAtMonotonicNs
    }
}

public enum SpotLagEvaluator: Sendable {
    public static func parseKlines(data: Data) throws -> [BinanceKline] {
        try JSONDecoder().decode([BinanceKline].self, from: data)
    }

    /// Evaluates Binance 1s spot lag vs Quotex broker ticks.
    /// Returns nil vote with `isAvailable = false` if unavailable, stale, or non-allowlisted.
    public static func evaluate(
        symbol: CanonicalSymbol,
        spotSnapshot: SpotLagSnapshot?,
        brokerTicks: [PriceTick],
        evalServerTime: TimeInterval,
        monotonicNowNs: UInt64
    ) -> VoterResult {
        guard !symbol.isOTC, symbol.binanceSpotSymbol != nil else {
            return VoterResult(
                id: LiveStrategyID.crossVenueSpotLag.rawValue,
                displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                vote: nil,
                isAvailable: false,
                reason: "Not a Live Crypto allowlist pair"
            )
        }

        guard let spot = spotSnapshot, spot.klines.count >= 5 else {
            return VoterResult(
                id: LiveStrategyID.crossVenueSpotLag.rawValue,
                displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                vote: nil,
                isAvailable: false,
                reason: "Binance spot feed unavailable"
            )
        }

        // Freshness check via monotonic fetch age and HTTP Date header
        let fetchAge = MonotonicClock.secondsBetween(startNs: spot.fetchedAtMonotonicNs, endNs: monotonicNowNs)
        if fetchAge > 10.0 {
            return VoterResult(
                id: LiveStrategyID.crossVenueSpotLag.rawValue,
                displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                vote: nil,
                isAvailable: false,
                reason: "Binance snapshot stale (>10s)"
            )
        }
        if let httpDate = spot.httpDate, let lastKline = spot.klines.last {
            let klineSkew = abs(httpDate.timeIntervalSince1970 - lastKline.closeTimeSeconds)
            if klineSkew > 15.0 {
                return VoterResult(
                    id: LiveStrategyID.crossVenueSpotLag.rawValue,
                    displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                    vote: nil,
                    isAvailable: false,
                    reason: "Binance kline clock lag"
                )
            }
        }

        // Require >= 3 broker ticks in last 10s, latest tick < 2s
        let recentBroker = brokerTicks.filter { (evalServerTime - $0.serverTimestamp) <= 10.0 && $0.serverTimestamp <= evalServerTime + 1.0 }
        guard recentBroker.count >= 3,
              let firstBroker = recentBroker.first,
              let lastBroker = recentBroker.last,
              (evalServerTime - lastBroker.serverTimestamp) < 2.0,
              firstBroker.priceDouble > 0 else {
            return VoterResult(
                id: LiveStrategyID.crossVenueSpotLag.rawValue,
                displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                vote: nil,
                isAvailable: false,
                reason: "Insufficient recent broker ticks (<3 in 10s or latest >=2s)"
            )
        }

        // Match Binance return over overlapping timestamp span
        let spanStart = firstBroker.serverTimestamp
        let matchedKlines = spot.klines.filter { $0.closeTimeSeconds >= spanStart - 2.0 }
        guard let kFirst = matchedKlines.first, let kLast = matchedKlines.last, kFirst.open > 0 else {
            return VoterResult(
                id: LiveStrategyID.crossVenueSpotLag.rawValue,
                displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                vote: nil,
                isAvailable: false,
                reason: "No overlapping Binance kline window"
            )
        }

        let binanceReturn = (kLast.close - kFirst.open) / kFirst.open
        let brokerReturn = (lastBroker.priceDouble - firstBroker.priceDouble) / firstBroker.priceDouble
        let returnDelta = binanceReturn - brokerReturn

        // Vote when |returnDelta| >= 0.04% (0.0004)
        if abs(returnDelta) >= 0.0004 {
            let dir: TradeDirection = returnDelta > 0 ? .call : .put
            let pct = String(format: "%+.3f%%", locale: Locale(identifier: "en_US_POSIX"), returnDelta * 100.0)
            return VoterResult(
                id: LiveStrategyID.crossVenueSpotLag.rawValue,
                displayName: LiveStrategyID.crossVenueSpotLag.displayName,
                vote: dir,
                isAvailable: true,
                reason: "Binance leads broker by \(pct)"
            )
        }

        return VoterResult(
            id: LiveStrategyID.crossVenueSpotLag.rawValue,
            displayName: LiveStrategyID.crossVenueSpotLag.displayName,
            vote: nil,
            isAvailable: true,
            reason: "Spot-broker spread aligned (<0.04%)"
        )
    }
}

// MARK: - DST-Safe IANA Session Quality Evaluator

public struct SessionQualityReport: Codable, Sendable, Equatable {
    public let activeSessions: [String]
    public let isLondonNYOverlap: Bool
    public let isLowLiquidityChop: Bool
    public let softPenaltyAmount: Double
    public let badgeText: String

    public init(
        activeSessions: [String],
        isLondonNYOverlap: Bool,
        isLowLiquidityChop: Bool,
        softPenaltyAmount: Double,
        badgeText: String
    ) {
        self.activeSessions = activeSessions
        self.isLondonNYOverlap = isLondonNYOverlap
        self.isLowLiquidityChop = isLowLiquidityChop
        self.softPenaltyAmount = softPenaltyAmount
        self.badgeText = badgeText
    }
}

public enum SessionQualityEvaluator: Sendable {
    /// Evaluates DST-safe IANA session windows:
    /// London (08:00-16:30 Europe/London), NY (08:00-17:00 America/New_York), Tokyo (09:00-15:00 Asia/Tokyo).
    /// Low-Liquidity Chop: NY rollover (17:00-19:00 America/New_York) or zero active sessions.
    /// Applies -0.08 soft penalty ONLY on Live FX / Metals / Indices (informational badge only on Live Crypto & OTC).
    public static func evaluate(at date: Date, symbol: CanonicalSymbol) -> SessionQualityReport {
        let londonMin = minutesSinceMidnight(date: date, tzIdentifier: "Europe/London")
        let nyMin = minutesSinceMidnight(date: date, tzIdentifier: "America/New_York")
        let tokyoMin = minutesSinceMidnight(date: date, tzIdentifier: "Asia/Tokyo")

        let inLondon = londonMin >= 480 && londonMin < 990   // 08:00 - 16:30
        let inNY = nyMin >= 480 && nyMin < 1020              // 08:00 - 17:00
        let inTokyo = tokyoMin >= 540 && tokyoMin < 900      // 09:00 - 15:00
        let inNYRollover = nyMin >= 1020 && nyMin < 1140     // 17:00 - 19:00

        var active: [String] = []
        if inTokyo { active.append("Tokyo") }
        if inLondon { active.append("London") }
        if inNY { active.append("New York") }

        let overlap = inLondon && inNY
        let lowLiq = inNYRollover || active.isEmpty

        let penalizeLowLiq = !symbol.isOTC && (symbol.assetClass == .forex || symbol.assetClass == .metal || symbol.assetClass == .index)
        let penalty = (lowLiq && penalizeLowLiq) ? 0.08 : 0.0

        let badge: String
        if overlap {
            badge = "London–NY Overlap"
        } else if lowLiq {
            badge = inNYRollover ? "NY Rollover (Low Liq)" : "Off-Session Chop"
        } else {
            badge = active.joined(separator: " + ")
        }

        return SessionQualityReport(
            activeSessions: active,
            isLondonNYOverlap: overlap,
            isLowLiquidityChop: lowLiq,
            softPenaltyAmount: penalty,
            badgeText: badge
        )
    }

    private static func minutesSinceMidnight(date: Date, tzIdentifier: String) -> Int {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: tzIdentifier) ?? TimeZone.gmt
        let comps = cal.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }
}
