import XCTest
@testable import QXSignalEngine

final class AggregatorAndParserTests: XCTestCase {

    func testSymbolNormalizerAndDynamicGrid() {
        let otc = SymbolNormalizer.normalize("EUR/USD (OTC)")
        XCTAssertEqual(otc.id, "EURUSD_OTC")
        XCTAssertTrue(otc.isOTC)
        XCTAssertEqual(otc.assetClass, .forex)
        XCTAssertEqual(otc.calendarCurrencies, ["EUR", "USD"])
        XCTAssertNil(otc.binanceSpotSymbol)
        XCTAssertEqual(otc.quotedDecimals, 5)

        let jpy = SymbolNormalizer.normalize("#USD-JPY_otc")
        XCTAssertEqual(jpy.id, "USDJPY_OTC")
        XCTAssertEqual(jpy.quotedDecimals, 3)
        let jpyGrid = SymbolNormalizer.roundGridStep(for: jpy, referencePrice: 154.25)
        XCTAssertEqual(jpyGrid.minor, 0.10, accuracy: 1e-9)
        XCTAssertEqual(jpyGrid.major, 0.50, accuracy: 1e-9)

        let btcLive = SymbolNormalizer.normalize("BTC/USD")
        XCTAssertEqual(btcLive.id, "BTCUSD")
        XCTAssertFalse(btcLive.isOTC)
        XCTAssertEqual(btcLive.binanceSpotSymbol, "BTCUSDT")
        XCTAssertEqual(btcLive.calendarCurrencies, ["USD"])

        let dax = SymbolNormalizer.normalize("GER40")
        XCTAssertEqual(dax.calendarCurrencies, ["EUR"])
        let uk = SymbolNormalizer.normalize("FTSE")
        XCTAssertEqual(uk.calendarCurrencies, ["GBP"])
        let jp = SymbolNormalizer.normalize("JP225")
        XCTAssertEqual(jp.calendarCurrencies, ["JPY"])

        let unknown = SymbolNormalizer.normalize("MYSTERYINDEX")
        XCTAssertEqual(unknown.calendarCurrencies, ["USD"])
        XCTAssertTrue(unknown.isUnknownCalendarMapping)
    }

    func testBackfillInstantWarmupAndIsolationFromLiveClock() {
        var agg = MTFCandleAggregator()
        let sym = SymbolNormalizer.normalize("EURUSD_otc")

        // Create 199 1m bars starting at an unaligned minute (+120s past a 10m boundary)
        // so leading incomplete 5m/10m stub is discarded while remaining >= 18 complete 10m bars seed full warmup.
        let baseEpoch: TimeInterval = 1_710_000_000 // divisible by 600
        let startEpoch = baseEpoch + 120.0
        var rawBars: [RawBar] = []
        for i in 0..<199 {
            let t = startEpoch + Double(i) * 60.0
            let p = 1.0800 + Double(i) * 0.0001
            rawBars.append(RawBar(openTime: t, closeTime: t + 60.0, open: p, high: p + 0.0002, low: p - 0.0001, close: p + 0.00005, volume: 10))
        }

        agg.ingestHistoricalBackfill(symbol: sym, bars: rawBars, periodSeconds: 60, monotonicNowNs: 1_000_000_000)

        // Backfill MUST NOT lock clock sync or set freshness to fresh
        XCTAssertEqual(agg.clockSync.state, .unsynced)
        let snapBeforeLive = agg.snapshot(for: sym.id, monotonicNowNs: 2_000_000_000)
        XCTAssertNotNil(snapBeforeLive)
        XCTAssertTrue(snapBeforeLive!.freshnessTier.isStale)
        if case .fullMTF(let b1, let b5, let b10) = snapBeforeLive!.warmupTier {
            XCTAssertEqual(b1, 199)
            XCTAssertGreaterThanOrEqual(b5, 38)
            XCTAssertGreaterThanOrEqual(b10, 18)
        } else {
            XCTFail("Expected fullMTF warmup from 199 1m backfill bars, got \(String(describing: snapBeforeLive?.warmupTier))")
        }

        // First 10m bar must be aligned to baseEpoch + 600 (leading incomplete 8-minute stub discarded)
        XCTAssertEqual(snapBeforeLive!.bars10M.first?.openTime, baseEpoch + 600.0)

        // Now ingest a live tick -> locks clock and becomes fresh
        let liveTime = startEpoch + 199.0 * 60.0 + 5.0
        agg.ingestLiveTick(symbol: sym, priceDecimal: Decimal(string: "1.09995")!, priceDouble: 1.09995, serverTimestamp: liveTime, volume: 1, monotonicNowNs: 2_000_000_000)
        let snapLive = agg.snapshot(for: sym.id, monotonicNowNs: 2_500_000_000)!
        XCTAssertEqual(snapLive.freshnessTier, .fresh)
        XCTAssertEqual(snapLive.clockSyncState, .locked)
    }

    func testHigherChartPeriodHoldsWarmupAndLRUPinning() {
        var agg = MTFCandleAggregator()
        let sym5m = SymbolNormalizer.normalize("GBPUSD_otc")
        let bar = RawBar(openTime: 1_710_000_000, closeTime: 1_710_000_300, open: 1.25, high: 1.26, low: 1.24, close: 1.255)
        agg.ingestHistoricalBackfill(symbol: sym5m, bars: [bar], periodSeconds: 300, monotonicNowNs: 1_000_000_000)
        let snap = agg.snapshot(for: sym5m.id, monotonicNowNs: 1_000_000_000)!
        XCTAssertTrue(snap.requiresLowerChartTimeframe)
        XCTAssertTrue(snap.bars1M.isEmpty)

        // Pin 11 symbols: LRU must never evict pinned symbols
        var pinnedIds: Set<String> = []
        for i in 1...11 {
            let s = SymbolNormalizer.normalize("SYM\(i)USD_otc")
            pinnedIds.insert(s.id)
            agg.pin(symbolId: s.id)
            agg.ingestLiveTick(symbol: s, priceDecimal: Decimal(1), priceDouble: 1.0, serverTimestamp: 1_710_000_100 + Double(i), monotonicNowNs: UInt64(i) * 1_000_000_000)
        }
        for id in pinnedIds {
            XCTAssertNotNil(agg.snapshot(for: id, monotonicNowNs: 12_000_000_000), "Pinned symbol \(id) must not be evicted")
        }
    }

    func testCausalPrefixInvarianceForPivots() {
        var bars: [ClosedBar] = []
        let base: TimeInterval = 1_710_000_000
        let pattern: [Double] = [1.0, 1.1, 1.3, 1.15, 1.05, 0.95, 1.08, 1.22, 1.40, 1.20, 1.10, 1.02, 1.25]
        for (i, p) in pattern.enumerated() {
            bars.append(ClosedBar(openTime: base + Double(i) * 60, closeTime: base + Double(i + 1) * 60, open: p, high: p + 0.02, low: p - 0.02, close: p))
        }

        let prefixBars = Array(bars.prefix(7))
        let prefixPivots = TechnicalIndicators.causalPivots(bars: prefixBars, left: 2, right: 2)
        let fullPivotsUpTo6 = TechnicalIndicators.causalPivots(bars: bars, left: 2, right: 2).filter { $0.confirmedAtIndex < 7 }
        XCTAssertEqual(prefixPivots, fullPivotsUpTo6)
    }

    func testSocketIOv4BinaryReassembly0x04AndSchemaDrift() {
        var parser = QuotexStreamParser()

        // 1. 451- placeholder followed by ping "2" (must NOT reset pending!) and binary attachment
        let ph = BridgeFramePayload(socketId: 7, seq: 1, direction: .incoming, isBinary: false, text: #"451-["quotes/stream",{"_placeholder":true,"num":0}]"#, receivedAtMonotonicNs: 1_000_000_000)
        XCTAssertTrue(parser.parse(ph).isEmpty)

        let ping = BridgeFramePayload(socketId: 7, seq: 2, direction: .incoming, isBinary: false, text: "2", receivedAtMonotonicNs: 1_100_000_000)
        XCTAssertTrue(parser.parse(ping).isEmpty)

        let attachmentJSON = #"["EURUSD_otc", 1710000010.5, 1.08452]"#
        let binAtt = BridgeFramePayload(socketId: 7, seq: 3, direction: .incoming, isBinary: true, base64Payload: Data(attachmentJSON.utf8).base64EncodedString(), receivedAtMonotonicNs: 1_200_000_000)
        let reassembled = parser.parse(binAtt)
        XCTAssertEqual(reassembled.count, 1)
        if case .tick(let sym, let dec, _, _, _) = reassembled[0] {
            XCTAssertEqual(sym.id, "EURUSD_OTC")
            XCTAssertEqual(PipMath.toIntegerPips(dec, decimals: 5), 108452)
        } else {
            XCTFail("Expected tick from 451- binary attachment")
        }

        // 2. Standalone 0x04 prefix before '[' JSON array
        var rawBytes = Data([0x04])
        rawBytes.append(Data(#"[["GBPUSD_otc", 1710000012.0, 1.26501]]"#.utf8))
        let standalone = BridgeFramePayload(socketId: 7, seq: 4, direction: .incoming, isBinary: true, base64Payload: rawBytes.base64EncodedString(), receivedAtMonotonicNs: 1_500_000_000)
        let standaloneEvts = parser.parse(standalone)
        XCTAssertEqual(standaloneEvts.count, 1)
        if case .tick(let sym, let dec, _, _, _) = standaloneEvts[0] {
            XCTAssertEqual(sym.id, "GBPUSD_OTC")
            XCTAssertEqual(PipMath.toIntegerPips(dec, decimals: 5), 126501)
        } else {
            XCTFail("Expected standalone 0x04 binary JSON tick")
        }

        // 2b. 451- placeholder followed by 0x04-prefixed binary JSON attachment
        let ph2 = BridgeFramePayload(socketId: 7, seq: 41, direction: .incoming, isBinary: false, text: #"451-["quotes/stream",{"_placeholder":true,"num":0}]"#, receivedAtMonotonicNs: 1_600_000_000)
        XCTAssertTrue(parser.parse(ph2).isEmpty)
        var rawAtt = Data([0x04])
        rawAtt.append(Data(#"[["GBPNZD_otc", 1710000014.0, 1.89814, 0]]"#.utf8))
        let binAtt2 = BridgeFramePayload(socketId: 7, seq: 42, direction: .incoming, isBinary: true, base64Payload: rawAtt.base64EncodedString(), receivedAtMonotonicNs: 1_700_000_000)
        let reassembled2 = parser.parse(binAtt2)
        XCTAssertEqual(reassembled2.count, 1)
        if case .tick(let sym, let dec, _, _, _) = reassembled2[0] {
            XCTAssertEqual(sym.id, "GBPNZD_OTC")
            XCTAssertEqual(PipMath.toIntegerPips(dec, decimals: 5), 189814)
        } else {
            XCTFail("Expected tick from 451- + 0x04 binary attachment")
        }

        // 3. Outgoing single-pair switch vs ignored batch probe
        let outSwitch = BridgeFramePayload(socketId: 7, seq: 5, direction: .outgoing, text: #"42["instruments/update",{"asset":"USDJPY_otc"}]"#, receivedAtMonotonicNs: 2_000_000_000)
        let switchEvts = parser.parse(outSwitch)
        XCTAssertEqual(switchEvts, [.activePairSwitch(symbol: SymbolNormalizer.normalize("USDJPY_otc"))])

        let outBatch = BridgeFramePayload(socketId: 7, seq: 6, direction: .outgoing, text: #"42["assets/list",{"assets":["EURUSD_otc","GBPUSD_otc"]}]"#, receivedAtMonotonicNs: 2_100_000_000)
        XCTAssertTrue(parser.parse(outBatch).isEmpty)

        // 4. Schema drift: >20 unparsed frames in 15s with 0 parsed quotes
        var driftParser = QuotexStreamParser()
        for i in 1...22 {
            let f = BridgeFramePayload(socketId: 9, seq: i, direction: .incoming, text: #"42["unknown/op",{"foo":"bar"}]"#, receivedAtMonotonicNs: UInt64(i) * 100_000_000)
            _ = driftParser.parse(f)
        }
        XCTAssertTrue(driftParser.schemaDriftDetected)
        XCTAssertEqual(driftParser.lastUnknownSkeletons.count, 5)
    }

    func testPayoutResolverThreeTierAndClosedMarketBlock() {
        var resolver = PayoutResolver()
        let nowNs: UInt64 = 10_000_000_000

        // Tier 3 manual estimate fallback
        let est = resolver.resolve(symbolId: "EURUSD_OTC", expirySeconds: 60, monotonicNowNs: nowNs, manualEstimateRate: 0.85)
        XCTAssertEqual(est.source, .manualEstimate)
        XCTAssertTrue(est.isEstimated)
        XCTAssertEqual(est.rate, 0.85, accuracy: 1e-9)

        // Tier 2 DOM overrides manual estimate
        resolver.update(PayoutQuote(canonicalSymbolId: "EURUSD_OTC", expirySeconds: 60, rate: 0.88, isOpen: true, source: .dom, updatedAtMonotonicNs: nowNs))
        let domRes = resolver.resolve(symbolId: "EURUSD_OTC", expirySeconds: 60, monotonicNowNs: nowNs + 2_000_000_000)
        XCTAssertEqual(domRes.source, .dom)
        XCTAssertEqual(domRes.rate, 0.88, accuracy: 1e-9)

        // Tier 1 WS reporting 0% / closed MUST hard-block and NEVER fall back to 85% Est.
        resolver.update(PayoutQuote(canonicalSymbolId: "EURUSD_OTC", expirySeconds: 60, rate: 0.0, isOpen: false, source: .webSocket, updatedAtMonotonicNs: nowNs + 3_000_000_000))
        let closedRes = resolver.resolve(symbolId: "EURUSD_OTC", expirySeconds: 60, monotonicNowNs: nowNs + 4_000_000_000)
        XCTAssertFalse(closedRes.isOpen)
        XCTAssertEqual(closedRes.rate, 0.0)
        XCTAssertFalse(closedRes.isEstimated)

        // Clear DOM payouts on pair switch
        resolver.clearDOMPayouts()
        let afterTTL = resolver.resolve(symbolId: "EURUSD_OTC", expirySeconds: 60, monotonicNowNs: nowNs + 20_000_000_000)
        XCTAssertEqual(afterTTL.source, .manualEstimate)
    }

    func testForexFactoryRSSBinanceAndLogRedactor() throws {
        // ForexFactory rejects HTML
        XCTAssertThrowsError(try ForexFactoryParser.parse(data: Data("<html>Request Denied</html>".utf8)))

        let ffJSON = """
        [
          {"title":"Non-Farm Employment Change","country":"USD","date":"2026-11-27T13:30:00-05:00","impact":"High","forecast":"200K","previous":"180K"},
          {"title":"US Bank Holiday","country":"USD","date":"2026-11-27T08:00:00-05:00","impact":"Holiday"}
        ]
        """
        let events = try ForexFactoryParser.parse(data: Data(ffJSON.utf8))
        XCTAssertEqual(events.count, 2)

        let eurusd = SymbolNormalizer.normalize("EURUSD")
        let nearNFP = ForexFactoryParser.parseISO8601TwoPass("2026-11-27T13:20:00-05:00")!
        let shield = ForexFactoryParser.evaluateShield(events: events, symbol: eurusd, now: nearNFP, windowMinutes: 20, mode: .hardVeto)
        XCTAssertTrue(shield.isHardVeto)

        // OTC ignores Live calendar shield
        let eurusdOTC = SymbolNormalizer.normalize("EURUSD_otc")
        let otcShield = ForexFactoryParser.evaluateShield(events: events, symbol: eurusdOTC, now: nearNFP, windowMinutes: 20, mode: .hardVeto)
        XCTAssertEqual(otcShield, .clear)

        // Binance 1s klines unkeyedContainer decoding
        let klineJSON = #"[[1710000000000,"65000.50","65010.00","64995.00","65008.25","12.5",1710000000999,"812500",42,"6.1","396500","0"]]"#
        let klines = try SpotLagEvaluator.parseKlines(data: Data(klineJSON.utf8))
        XCTAssertEqual(klines.count, 1)
        XCTAssertEqual(klines[0].close, 65008.25, accuracy: 1e-6)

        // RSS parser rejects HTML and parses valid RSS
        let now = ForexFactoryParser.parseISO8601TwoPass("2026-11-27T18:00:00Z")!
        let rssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel>
          <item><title>Fed signals patience</title><pubDate>Fri, 27 Nov 2026 17:45:00 +0000</pubDate></item>
          <item><title>Old headline</title><pubDate>Fri, 27 Nov 2026 15:00:00 +0000</pubDate></item>
        </channel></rss>
        """
        let headlines = RSSFeedParser.parse(data: Data(rssXML.utf8), sourceName: "TestRSS", now: now)
        XCTAssertEqual(headlines.count, 1)
        XCTAssertTrue(headlines[0].isFreshForSentiment)
        XCTAssertTrue(RSSFeedParser.parse(data: Data("<!DOCTYPE html><html>403</html>".utf8), sourceName: "HTML", now: now).isEmpty)

        // LogRedactor redacts BEFORE truncating
        let dirty = #"{"ssid":"superSecret12345","liveBalance":9876.54,"email":"trader@example.com","jwt":"eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTYifQ.sig12345"} ?cf_clearance=abc999"#
        let redacted = LogRedactor.redact(dirty, maxLength: 90)
        XCTAssertFalse(redacted.contains("superSecret12345"))
        XCTAssertFalse(redacted.contains("9876.54"))
        XCTAssertFalse(redacted.contains("trader@example.com"))
        XCTAssertFalse(redacted.contains("eyJhbGciOiJIUzI1NiJ9"))
        XCTAssertFalse(redacted.contains("abc999"))
    }
}
