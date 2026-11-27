import Foundation
import QXSignalEngine

// MARK: - Live Market Research Bundle

public struct LiveResearchBundle: Sendable, Equatable {
    public let calendarShield: CalendarShieldStatus
    public let headlines: [RSSHeadline]
    public let rssUnverified: Bool
    public let spotLagSnapshot: SpotLagSnapshot?
    public let usedCachedCalendar: Bool

    public static let otcBypass = LiveResearchBundle(
        calendarShield: .clear,
        headlines: [],
        rssUnverified: false,
        spotLagSnapshot: nil,
        usedCachedCalendar: false
    )
}

// MARK: - Live Market Research Service (Actor-Isolated, Bounded Timeouts, Conditional GET)

public actor LiveMarketResearchService {
    private static let forexFactoryURL = URL(string: "https://nfs.faireconomy.media/ff_calendar_thisweek.json")!

    private struct CalendarDiskCache: Codable {
        let weekKey: String
        let etag: String?
        let lastModified: String?
        let fetchedAt: Date
        let events: [EconomicEvent]
    }

    private struct RSSCacheEntry {
        let fetchedAtMonotonicNs: UInt64
        let headlines: [RSSHeadline]
        let backoffUntilMonotonicNs: UInt64
    }

    private let session: URLSession
    private let cacheDirectoryURL: URL
    private let logger: ForensicLogSink

    private var cachedCalendar: CalendarDiskCache?
    private var lastCalendarFetchMonotonicNs: UInt64 = 0
    private var calendarRetryAfterMonotonicNs: UInt64 = 0

    private var rssCacheByURL: [String: RSSCacheEntry] = [:]
    private var binanceCacheBySymbol: [String: SpotLagSnapshot] = [:]
    private var binanceBackoffUntilMonotonicNs: UInt64 = 0

    public init(
        logger: ForensicLogSink = ForensicLogger.shared,
        cacheDirectoryURL: URL? = nil
    ) {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4.0
        config.timeoutIntervalForResource = 5.0
        config.waitsForConnectivity = false
        self.session = URLSession(configuration: config)
        self.logger = logger

        let fm = FileManager.default
        let dir = cacheDirectoryURL
            ?? (fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory)
                .appendingPathComponent("ConfluenceQXResearch", isDirectory: true)
        self.cacheDirectoryURL = dir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)

        self.cachedCalendar = Self.loadDiskCalendarCache(in: dir)
    }

    // MARK: - Launch / Background Prefetch

    public func prefetchCalendarIfNeeded(now: Date = Date()) async {
        _ = await fetchForexFactoryCalendar(now: now, forceRefresh: false)
    }

    public func prefetchForLivePair(symbol: CanonicalSymbol, customRSSFeeds: [String], now: Date = Date()) async {
        guard !symbol.isOTC else { return }
        async let cal = fetchForexFactoryCalendar(now: now, forceRefresh: false)
        async let rss = fetchRSSHeadlines(customURLs: customRSSFeeds, now: now)
        async let spot: SpotLagSnapshot? = {
            if let binanceSym = symbol.binanceSpotSymbol {
                return await fetchBinanceSpotLag(canonicalId: symbol.id, binanceSymbol: binanceSym)
            }
            return nil
        }()
        _ = await (cal, rss, spot)
    }

    // MARK: - Generate Signal Concurrent Refresh (Adaptive Budget Cap)

    public func gatherContextForSignal(
        symbol: CanonicalSymbol,
        config: EngineConfigSnapshot,
        evalServerTime: TimeInterval,
        now: Date = Date()
    ) async -> LiveResearchBundle {
        guard !symbol.isOTC else {
            return .otcBypass
        }

        // Cap concurrent refresh to min(2.5s, max(0.8s, secondsUntilNextMinute - 1.5s)) during :45-:59 (else 2.5s)
        let sec = evalServerTime > 0 ? (evalServerTime.truncatingRemainder(dividingBy: 60.0)) : 0.0
        let budgetSeconds: Double
        if sec >= 45.0 {
            let untilNextMinute = max(0.0, 60.0 - sec)
            budgetSeconds = min(2.5, max(0.8, untilNextMinute - 1.5))
        } else {
            budgetSeconds = 2.5
        }

        let budgetNs = UInt64(budgetSeconds * 1_000_000_000.0)
        let customFeeds = config.customRSSFeeds
        let binanceSym = symbol.binanceSpotSymbol

        let refreshed = await withTaskGroup(of: RefreshPiece.self) { group -> (cal: CalendarFetchOutcome?, rss: ([RSSHeadline], Bool)?, spot: SpotLagSnapshot?) in
            group.addTask {
                let outcome = await self.fetchForexFactoryCalendar(now: now, forceRefresh: false)
                return .calendar(outcome)
            }
            group.addTask {
                let outcome = await self.fetchRSSHeadlines(customURLs: customFeeds, now: now)
                return .rss(outcome.headlines, outcome.unverified)
            }
            if let binanceSym {
                group.addTask {
                    let snap = await self.fetchBinanceSpotLag(canonicalId: symbol.id, binanceSymbol: binanceSym)
                    return .spot(snap)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: budgetNs)
                return .timeout
            }

            var calResult: CalendarFetchOutcome?
            var rssResult: ([RSSHeadline], Bool)?
            var spotResult: SpotLagSnapshot?

            for await piece in group {
                switch piece {
                case .calendar(let c):
                    calResult = c
                case .rss(let h, let unv):
                    rssResult = (h, unv)
                case .spot(let s):
                    spotResult = s
                case .timeout:
                    group.cancelAll()
                    break
                }
                if calResult != nil && rssResult != nil && (binanceSym == nil || spotResult != nil) {
                    group.cancelAll()
                    break
                }
            }
            return (calResult, rssResult, spotResult)
        }

        // Fail open using cached calendar if refresh timed out
        let finalCal = refreshed.cal ?? fallbackCalendarOutcome(now: now)
        let shield: CalendarShieldStatus
        if finalCal.verified {
            shield = ForexFactoryParser.evaluateShield(
                events: finalCal.events,
                symbol: symbol,
                now: now,
                windowMinutes: config.newsWindowMinutes,
                mode: config.newsKillSwitchMode
            )
        } else {
            shield = .unverified(reason: finalCal.unverifiedReason ?? "Offline")
        }

        let finalRSS = refreshed.rss ?? ([], true)
        let finalSpot = refreshed.spot ?? binanceCacheBySymbol[symbol.id]

        return LiveResearchBundle(
            calendarShield: shield,
            headlines: finalRSS.0,
            rssUnverified: finalRSS.1,
            spotLagSnapshot: finalSpot,
            usedCachedCalendar: finalCal.usedCache
        )
    }

    private enum RefreshPiece: Sendable {
        case calendar(CalendarFetchOutcome)
        case rss([RSSHeadline], Bool)
        case spot(SpotLagSnapshot?)
        case timeout
    }

    private struct CalendarFetchOutcome: Sendable {
        let events: [EconomicEvent]
        let verified: Bool
        let usedCache: Bool
        let unverifiedReason: String?
    }

    // MARK: - ForexFactory Conditional GET + Disk Cache (Hourly Floor, 5m Retry Backoff)

    private func fallbackCalendarOutcome(now: Date) -> CalendarFetchOutcome {
        let weekKey = ForexFactoryParser.forexTradingWeekKey(for: now)
        if let cache = cachedCalendar, cache.weekKey == weekKey {
            return CalendarFetchOutcome(events: cache.events, verified: true, usedCache: true, unverifiedReason: nil)
        }
        return CalendarFetchOutcome(events: [], verified: false, usedCache: false, unverifiedReason: "Timeout")
    }

    private func fetchForexFactoryCalendar(now: Date, forceRefresh: Bool) async -> CalendarFetchOutcome {
        let nowNs = MonotonicClock.nowNanoseconds()
        let weekKey = ForexFactoryParser.forexTradingWeekKey(for: now)

        // Hourly refresh floor when current trading-week cache is valid
        if !forceRefresh,
           let cache = cachedCalendar,
           cache.weekKey == weekKey,
           lastCalendarFetchMonotonicNs > 0,
           MonotonicClock.secondsBetween(startNs: lastCalendarFetchMonotonicNs, endNs: nowNs) < 3600.0 {
            return CalendarFetchOutcome(events: cache.events, verified: true, usedCache: true, unverifiedReason: nil)
        }

        // 5-minute retry backoff after error/429
        if nowNs < calendarRetryAfterMonotonicNs {
            return fallbackCalendarOutcome(now: now)
        }

        var req = URLRequest(url: Self.forexFactoryURL)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let cache = cachedCalendar, cache.weekKey == weekKey {
            if let etag = cache.etag { req.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let lm = cache.lastModified { req.setValue(lm, forHTTPHeaderField: "If-Modified-Since") }
        }

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                calendarRetryAfterMonotonicNs = nowNs &+ 300_000_000_000
                return fallbackCalendarOutcome(now: now)
            }

            if http.statusCode == 304, let cache = cachedCalendar, cache.weekKey == weekKey {
                lastCalendarFetchMonotonicNs = nowNs
                return CalendarFetchOutcome(events: cache.events, verified: true, usedCache: true, unverifiedReason: nil)
            }

            if http.statusCode == 429 || http.statusCode != 200 {
                calendarRetryAfterMonotonicNs = nowNs &+ 300_000_000_000
                logger.log(level: .warn, subsystem: "Research", message: "ForexFactory HTTP \(http.statusCode); using cache", metadata: [:], fileID: #fileID, function: #function, line: #line)
                return fallbackCalendarOutcome(now: now)
            }

            let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
            if contentType.contains("text/html") {
                calendarRetryAfterMonotonicNs = nowNs &+ 300_000_000_000
                logger.log(level: .warn, subsystem: "Research", message: "ForexFactory returned HTML instead of JSON", metadata: [:], fileID: #fileID, function: #function, line: #line)
                return fallbackCalendarOutcome(now: now)
            }

            let events = try ForexFactoryParser.parse(data: data)
            let newCache = CalendarDiskCache(
                weekKey: weekKey,
                etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                fetchedAt: now,
                events: events
            )
            cachedCalendar = newCache
            lastCalendarFetchMonotonicNs = nowNs
            saveDiskCalendarCache(newCache)
            return CalendarFetchOutcome(events: events, verified: true, usedCache: false, unverifiedReason: nil)
        } catch {
            calendarRetryAfterMonotonicNs = nowNs &+ 300_000_000_000
            return fallbackCalendarOutcome(now: now)
        }
    }

    // MARK: - RSS / Atom Fetch (5m Cache, 10m 403/429 Backoff, HTML Rejection)

    private func fetchRSSHeadlines(customURLs: [String], now: Date) async -> (headlines: [RSSHeadline], unverified: Bool) {
        let allURLs = (RSSFeedParser.defaultFeedURLs + customURLs)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let uniqueURLs = Array(NSOrderedSet(array: allURLs)) as? [String] ?? allURLs

        var collected: [RSSHeadline] = []
        var succeededFeeds = 0
        let nowNs = MonotonicClock.nowNanoseconds()

        for urlString in uniqueURLs {
            if let entry = rssCacheByURL[urlString] {
                if nowNs < entry.backoffUntilMonotonicNs {
                    continue
                }
                if MonotonicClock.secondsBetween(startNs: entry.fetchedAtMonotonicNs, endNs: nowNs) < 300.0 {
                    collected.append(contentsOf: entry.headlines)
                    succeededFeeds += 1
                    continue
                }
            }

            guard let url = URL(string: urlString), let host = url.host else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("application/rss+xml, application/xml, text/xml", forHTTPHeaderField: "Accept")

            do {
                let (data, response) = try await session.data(for: req)
                guard let http = response as? HTTPURLResponse else { continue }
                if http.statusCode == 403 || http.statusCode == 429 {
                    rssCacheByURL[urlString] = RSSCacheEntry(
                        fetchedAtMonotonicNs: nowNs,
                        headlines: [],
                        backoffUntilMonotonicNs: nowNs &+ 600_000_000_000 // 10m backoff
                    )
                    continue
                }
                guard http.statusCode == 200 else { continue }
                let ct = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
                if ct.contains("text/html") { continue }

                let parsed = RSSFeedParser.parse(data: data, sourceName: host, now: now)
                rssCacheByURL[urlString] = RSSCacheEntry(
                    fetchedAtMonotonicNs: nowNs,
                    headlines: parsed,
                    backoffUntilMonotonicNs: 0
                )
                collected.append(contentsOf: parsed)
                succeededFeeds += 1
            } catch {
                continue
            }
        }

        return (collected.sorted { $0.publishedAt > $1.publishedAt }, succeededFeeds == 0)
    }

    // MARK: - Binance 1s Klines (Live Crypto Allowlist Only)

    private func fetchBinanceSpotLag(canonicalId: String, binanceSymbol: String) async -> SpotLagSnapshot? {
        let nowNs = MonotonicClock.nowNanoseconds()
        if nowNs < binanceBackoffUntilMonotonicNs {
            return nil
        }

        guard let url = URL(string: "https://data-api.binance.vision/api/v3/klines?symbol=\(binanceSymbol)&interval=1s&limit=15") else {
            return nil
        }

        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 451 || http.statusCode == 429 || http.statusCode == 418 {
                binanceBackoffUntilMonotonicNs = nowNs &+ 300_000_000_000
                return nil
            }
            guard http.statusCode == 200 else { return nil }
            let klines = try SpotLagEvaluator.parseKlines(data: data)
            let httpDate = http.value(forHTTPHeaderField: "Date").flatMap { RSSFeedParser.parseHeadlineDate($0) }
            let snap = SpotLagSnapshot(
                symbolId: canonicalId,
                klines: klines,
                httpDate: httpDate,
                fetchedAtMonotonicNs: MonotonicClock.nowNanoseconds()
            )
            binanceCacheBySymbol[canonicalId] = snap
            return snap
        } catch {
            return nil
        }
    }

    // MARK: - Disk Cache Helpers

    private static func loadDiskCalendarCache(in dir: URL) -> CalendarDiskCache? {
        let url = dir.appendingPathComponent("ff_calendar_cache.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(CalendarDiskCache.self, from: data)
    }

    private func saveDiskCalendarCache(_ cache: CalendarDiskCache) {
        let url = cacheDirectoryURL.appendingPathComponent("ff_calendar_cache.json")
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(cache) {
            try? data.write(to: url, options: [.atomic])
        }
    }
}
