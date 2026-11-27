import Foundation

// MARK: - Raw Wire Types

public enum FrameDirection: String, Codable, Sendable {
    case incoming = "IN"
    case outgoing = "OUT"
    case close = "CLOSE"
    case error = "ERROR"
}

public struct BridgeFramePayload: Codable, Sendable, Equatable {
    public let socketId: Int
    public let seq: Int
    public let direction: FrameDirection
    public let isBinary: Bool
    public let text: String?
    public let base64Payload: String?
    public let receivedAtMonotonicNs: UInt64
    public let receivedAtWall: Date

    public init(
        socketId: Int,
        seq: Int,
        direction: FrameDirection,
        isBinary: Bool = false,
        text: String? = nil,
        base64Payload: String? = nil,
        receivedAtMonotonicNs: UInt64,
        receivedAtWall: Date = Date()
    ) {
        self.socketId = socketId
        self.seq = seq
        self.direction = direction
        self.isBinary = isBinary
        self.text = text
        self.base64Payload = base64Payload
        self.receivedAtMonotonicNs = receivedAtMonotonicNs
        self.receivedAtWall = receivedAtWall
    }
}

public struct RawBar: Codable, Sendable, Equatable {
    public let openTime: TimeInterval
    public let closeTime: TimeInterval
    public let open: Double
    public let high: Double
    public let low: Double
    public let close: Double
    public let openDecimal: Decimal
    public let closeDecimal: Decimal
    public let volume: Double

    public init(
        openTime: TimeInterval,
        closeTime: TimeInterval,
        open: Double,
        high: Double,
        low: Double,
        close: Double,
        openDecimal: Decimal? = nil,
        closeDecimal: Decimal? = nil,
        volume: Double = 0
    ) {
        self.openTime = openTime
        self.closeTime = closeTime
        self.open = open
        self.high = high
        self.low = low
        self.close = close
        self.openDecimal = openDecimal ?? Decimal(string: String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), open), locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(open)
        self.closeDecimal = closeDecimal ?? Decimal(string: String(format: "%.8f", locale: Locale(identifier: "en_US_POSIX"), close), locale: Locale(identifier: "en_US_POSIX")) ?? Decimal(close)
        self.volume = volume
    }
}

public enum ParsedQuotexEvent: Sendable, Equatable {
    case tick(symbol: CanonicalSymbol, priceDecimal: Decimal, priceDouble: Double, serverTimestamp: TimeInterval, volume: Double)
    case historyBackfill(symbol: CanonicalSymbol, periodSeconds: Int, bars: [RawBar])
    case payoutUpdate(symbol: CanonicalSymbol, expirySeconds: Int, rate: Double, isOpen: Bool)
    case activePairSwitch(symbol: CanonicalSymbol)
    case orderClosed(
        orderId: String,
        symbol: CanonicalSymbol,
        openPriceDecimal: Decimal,
        closePriceDecimal: Decimal,
        profitDecimal: Decimal,
        direction: TradeDirection?,
        openTime: TimeInterval,
        closeTime: TimeInterval
    )
    case socketReset(socketId: Int)
    case unknownFrame(redactedSkeleton: String)
}

// MARK: - Socket.IO v4 + Quotex Stream Parser

public struct QuotexStreamParser: Sendable {
    private struct PendingBinaryPacket: Sendable {
        let eventName: String
        let jsonBody: String
        let expectedAttachments: Int
        var receivedAttachments: [Data]
        let createdAtMonotonicNs: UInt64
    }

    private struct FrameStatSample: Sendable {
        let monotonicNs: UInt64
        let parsedQuote: Bool
    }

    public static let incompleteAttachmentTTLNs: UInt64 = 5_000_000_000 // 5s
    public static let driftWindowNs: UInt64 = 15_000_000_000 // 15s

    private var pendingBySocket: [Int: PendingBinaryPacket] = [:]
    private var recentFrameStats: [FrameStatSample] = []
    public private(set) var lastUnknownSkeletons: [String] = []
    public private(set) var totalRawFramesInWindow: Int = 0
    public private(set) var totalParsedQuotesInWindow: Int = 0

    /// True if >20 raw frames arrived within 15s with 0 parsed quotes.
    public var schemaDriftDetected: Bool {
        totalRawFramesInWindow > 20 && totalParsedQuotesInWindow == 0
    }

    private static let singlePairSwitchOpcodes: Set<String> = [
        "instruments/update",
        "chart_notification/get",
        "depth/follow",
        "history/load",
        "history/get",
        "tick/subscribe",
        "changeSymbol",
        "chart/subscribe"
    ]

    private static let ignoredBatchOpcodes: Set<String> = [
        "assets/list",
        "quotes/stream",
        "payouts",
        "instruments/list",
        "watchlist/update"
    ]

    public init() {}

    public mutating func resetAll() {
        pendingBySocket.removeAll()
        recentFrameStats.removeAll()
        lastUnknownSkeletons.removeAll()
        totalRawFramesInWindow = 0
        totalParsedQuotesInWindow = 0
    }

    public mutating func purgeSocket(_ socketId: Int) {
        pendingBySocket.removeValue(forKey: socketId)
    }

    public mutating func parse(_ frame: BridgeFramePayload) -> [ParsedQuotexEvent] {
        expireStalePending(nowNs: frame.receivedAtMonotonicNs)

        if frame.direction == .close || frame.direction == .error {
            pendingBySocket.removeValue(forKey: frame.socketId)
            return [.socketReset(socketId: frame.socketId)]
        }

        if frame.direction == .outgoing {
            return parseOutgoing(frame)
        }

        // Incoming frame
        // Engine.IO ping/pong ("2"/"3") bypass without resetting pending binary attachments
        if !frame.isBinary, let text = frame.text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed == "2" || trimmed == "3" || trimmed.isEmpty {
                return []
            }
            // Engine.IO open ("0...") or Socket.IO disconnect ("41...") purges reconstructor
            if trimmed.hasPrefix("0") || trimmed.hasPrefix("41") {
                pendingBySocket.removeValue(forKey: frame.socketId)
                return [.socketReset(socketId: frame.socketId)]
            }
            if trimmed == "40" || trimmed.hasPrefix("40{") || trimmed.hasPrefix("40/") {
                return []
            }
        }

        var events: [ParsedQuotexEvent] = []
        var isPendingHeaderOnly = false

        if frame.isBinary {
            guard let rawData = extractBinaryData(from: frame) else {
                recordStat(nowNs: frame.receivedAtMonotonicNs, parsedQuote: false)
                return []
            }

            // If this socket has a pending 45<N>- / 46<N>- binary event, attach raw bytes
            if var pending = pendingBySocket[frame.socketId] {
                pending.receivedAttachments.append(rawData)
                if pending.receivedAttachments.count >= pending.expectedAttachments {
                    pendingBySocket.removeValue(forKey: frame.socketId)
                    events = decodeReassembledBinaryEvent(pending, socketId: frame.socketId, nowNs: frame.receivedAtMonotonicNs, wall: frame.receivedAtWall)
                } else {
                    pendingBySocket[frame.socketId] = pending
                    return []
                }
            } else {
                // Standalone binary-JSON / Engine.IO frame: strip leading 0x04 when followed by '[', '{', or '4'
                let cleanedData = stripLeadingEngineIOBinaryPrefix(rawData)

                if let utf8 = String(data: cleanedData, encoding: .utf8) {
                    let trimmed = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.hasPrefix("42") || trimmed.hasPrefix("45") || trimmed.hasPrefix("46") {
                        events = parseIncomingTextPacket(trimmed, socketId: frame.socketId, nowNs: frame.receivedAtMonotonicNs, wall: frame.receivedAtWall)
                    } else {
                        events = decodePayloadText(trimmed, eventHint: nil, defaultWall: frame.receivedAtWall)
                    }
                } else {
                    let skeleton = "binary(\(rawData.count)B)"
                    appendUnknownSkeleton(skeleton)
                    events = [.unknownFrame(redactedSkeleton: skeleton)]
                }
            }
        } else if let text = frame.text {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let hadPendingBefore = pendingBySocket[frame.socketId] != nil
            events = parseIncomingTextPacket(trimmed, socketId: frame.socketId, nowNs: frame.receivedAtMonotonicNs, wall: frame.receivedAtWall)
            if events.isEmpty && !hadPendingBefore && pendingBySocket[frame.socketId] != nil {
                isPendingHeaderOnly = true
            }
        }

        if isPendingHeaderOnly {
            return []
        }

        let hasQuote = events.contains { evt in
            switch evt {
            case .tick, .historyBackfill, .payoutUpdate, .orderClosed:
                return true
            case .activePairSwitch, .socketReset, .unknownFrame:
                return false
            }
        }

        recordStat(nowNs: frame.receivedAtMonotonicNs, parsedQuote: hasQuote)
        return events
    }

    // MARK: - Outgoing Pair Switch Detection

    private func parseOutgoing(_ frame: BridgeFramePayload) -> [ParsedQuotexEvent] {
        guard let text = frame.text, !text.isEmpty else { return [] }
        guard let (eventName, payloadJSON) = extractSocketIOEvent(from: text) else { return [] }

        if Self.ignoredBatchOpcodes.contains(eventName) {
            return []
        }

        guard Self.singlePairSwitchOpcodes.contains(eventName) else {
            return []
        }

        guard let data = payloadJSON.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) else {
            return []
        }

        // Expect single-pair payload (either String asset or Dict with single "asset"/"symbol"/"pair", never an array of multiple assets)
        if let arr = obj as? [Any], arr.count >= 2 {
            let arg = arr[1]
            if let assetStr = arg as? String, !assetStr.isEmpty {
                return [.activePairSwitch(symbol: SymbolNormalizer.normalize(assetStr))]
            }
            if let dict = arg as? [String: Any] {
                if let list = dict["assets"] as? [Any], list.count > 1 {
                    return []
                }
                if let asset = (dict["asset"] ?? dict["symbol"] ?? dict["pair"]) as? String, !asset.isEmpty {
                    return [.activePairSwitch(symbol: SymbolNormalizer.normalize(asset))]
                }
            }
        }
        return []
    }

    // MARK: - Socket.IO Text Packet Parsing (42, 45<N>-, 46<N>-)

    private mutating func parseIncomingTextPacket(
        _ rawText: String,
        socketId: Int,
        nowNs: UInt64,
        wall: Date
    ) -> [ParsedQuotexEvent] {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        // Binary event placeholder: 45<N>-[...] or 46<N>-[...]
        if text.hasPrefix("45") || text.hasPrefix("46") {
            let afterPrefix = text.dropFirst(2)
            if let dashIdx = afterPrefix.firstIndex(of: "-") {
                let countStr = String(afterPrefix[..<dashIdx])
                let expectedCount = Int(countStr) ?? 1
                let remainder = String(afterPrefix[afterPrefix.index(after: dashIdx)...])
                let jsonBody = stripNamespaceAndAck(remainder)
                let eventName = extractFirstArrayString(from: jsonBody) ?? "binary_event"
                if expectedCount > 0 {
                    pendingBySocket[socketId] = PendingBinaryPacket(
                        eventName: eventName,
                        jsonBody: jsonBody,
                        expectedAttachments: expectedCount,
                        receivedAttachments: [],
                        createdAtMonotonicNs: nowNs
                    )
                    return []
                } else {
                    return decodePayloadText(jsonBody, eventHint: eventName, defaultWall: wall)
                }
            }
        }

        // Standard Socket.IO event: 42[/ns,][ackId][...]
        if text.hasPrefix("42") {
            let remainder = String(text.dropFirst(2))
            let jsonBody = stripNamespaceAndAck(remainder)
            let eventName = extractFirstArrayString(from: jsonBody)
            return decodePayloadText(jsonBody, eventHint: eventName, defaultWall: wall)
        }

        // Raw JSON array or object fallback
        if text.hasPrefix("[") || text.hasPrefix("{") {
            return decodePayloadText(text, eventHint: nil, defaultWall: wall)
        }

        let skeleton = LogRedactor.frameSkeleton(text)
        appendUnknownSkeleton(skeleton)
        return [.unknownFrame(redactedSkeleton: skeleton)]
    }

    private func stripLeadingEngineIOBinaryPrefix(_ rawData: Data) -> Data {
        guard rawData.count >= 2, rawData[rawData.startIndex] == 0x04 else {
            return rawData
        }
        let second = rawData[rawData.index(after: rawData.startIndex)]
        // Strip Engine.IO binary message prefix (0x04) when followed by '[', '{', or '4'
        if second == 0x5B || second == 0x7B || second == 0x34 {
            return rawData.dropFirst()
        }
        return rawData
    }

    private mutating func decodeReassembledBinaryEvent(
        _ pending: PendingBinaryPacket,
        socketId: Int,
        nowNs: UInt64,
        wall: Date
    ) -> [ParsedQuotexEvent] {
        var events: [ParsedQuotexEvent] = []
        for attachment in pending.receivedAttachments {
            let cleaned = stripLeadingEngineIOBinaryPrefix(attachment)
            if let utf8 = String(data: cleaned, encoding: .utf8) {
                let trimmed = utf8.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("42") {
                    let parsed = parseIncomingTextPacket(trimmed, socketId: socketId, nowNs: nowNs, wall: wall)
                    events.append(contentsOf: parsed)
                } else {
                    let parsed = decodePayloadText(trimmed, eventHint: pending.eventName, defaultWall: wall)
                    events.append(contentsOf: parsed)
                }
            }
        }
        if events.isEmpty {
            let skeleton = LogRedactor.frameSkeleton("\(pending.eventName):\(pending.jsonBody)")
            appendUnknownSkeleton(skeleton)
            return [.unknownFrame(redactedSkeleton: skeleton)]
        }
        return events
    }

    // MARK: - Domain Payload Decoding (Decimal-Direct)

    private mutating func decodePayloadText(
        _ jsonText: String,
        eventHint: String?,
        defaultWall: Date
    ) -> [ParsedQuotexEvent] {
        guard let data = jsonText.data(using: .utf8),
              let parsedObj = try? JSONSerialization.jsonObject(with: data) else {
            let skeleton = LogRedactor.frameSkeleton(jsonText)
            appendUnknownSkeleton(skeleton)
            return [.unknownFrame(redactedSkeleton: skeleton)]
        }

        // Extract raw numeric strings for Decimal-direct precision (never going through Double)
        let rawNumberTokens = DecimalTokenExtractor.extractNumericStrings(from: jsonText)

        // Case 1: Socket.IO ["eventName", payload]
        if let arr = parsedObj as? [Any], let firstStr = arr.first as? String, arr.count >= 2 {
            let payload = arr[1]
            let lowerEvent = firstStr.lowercased()

            if lowerEvent.contains("orders/closed") || lowerEvent.contains("order/closed") || lowerEvent == "closeorder" {
                let evts = parseClosedOrders(payload: payload, rawText: jsonText)
                if !evts.isEmpty { return evts }
            }

            if lowerEvent.contains("history") || lowerEvent.contains("candles") {
                let evts = parseHistoryPayload(payload: payload, rawText: jsonText)
                if !evts.isEmpty { return evts }
            }

            if lowerEvent.contains("payout") || lowerEvent.contains("instruments") || lowerEvent.contains("assets") {
                let evts = parsePayoutPayload(payload: payload)
                if !evts.isEmpty { return evts }
            }

            if lowerEvent.contains("tick") || lowerEvent.contains("quote") || lowerEvent.contains("stream") {
                let evts = parseTicksPayload(payload: payload, rawNumbers: rawNumberTokens, defaultWall: defaultWall)
                if !evts.isEmpty { return evts }
            }

            // Fallback inspect inner payload
            let inner = decodeGenericObject(payload, eventHint: firstStr, rawText: jsonText, rawNumbers: rawNumberTokens, defaultWall: defaultWall)
            if !inner.isEmpty { return inner }
        }

        let generic = decodeGenericObject(parsedObj, eventHint: eventHint, rawText: jsonText, rawNumbers: rawNumberTokens, defaultWall: defaultWall)
        if !generic.isEmpty {
            return generic
        }

        let skeleton = LogRedactor.frameSkeleton(jsonText)
        appendUnknownSkeleton(skeleton)
        return [.unknownFrame(redactedSkeleton: skeleton)]
    }

    private func decodeGenericObject(
        _ obj: Any,
        eventHint: String?,
        rawText: String,
        rawNumbers: [String],
        defaultWall: Date
    ) -> [ParsedQuotexEvent] {
        let hintLower = (eventHint ?? "").lowercased()

        if hintLower.contains("orders/closed") || hintLower.contains("order/closed") {
            let evts = parseClosedOrders(payload: obj, rawText: rawText)
            if !evts.isEmpty { return evts }
        }

        if let dict = obj as? [String: Any] {
            // Closed order object
            if dict["openPrice"] != nil && dict["closePrice"] != nil {
                let evts = parseClosedOrders(payload: dict, rawText: rawText)
                if !evts.isEmpty { return evts }
            }
            // History object: {"asset": "...", "period": 60, "history": [[ts, price], ...] or "candles": [...]}
            if dict["history"] != nil || dict["candles"] != nil || dict["data"] != nil {
                let evts = parseHistoryPayload(payload: dict, rawText: rawText)
                if !evts.isEmpty { return evts }
            }
            // Payout object
            if dict["payment"] != nil || dict["payout"] != nil || dict["profit"] != nil || dict["is_open"] != nil {
                let evts = parsePayoutPayload(payload: dict)
                if !evts.isEmpty { return evts }
            }
            // Single tick dict
            if let asset = (dict["asset"] ?? dict["symbol"] ?? dict["pair"]) as? String,
               let priceVal = dict["price"] ?? dict["value"] ?? dict["quote"] {
                let priceDec = decimalFromJSON(value: priceVal, keyHints: ["price", "value", "quote"], rawText: rawText)
                let priceDbl = NSDecimalNumber(decimal: priceDec).doubleValue
                let ts = parseTimestamp(dict["time"] ?? dict["timestamp"], fallback: defaultWall.timeIntervalSince1970)
                let vol = doubleValue(dict["volume"]) ?? 1.0
                return [.tick(symbol: SymbolNormalizer.normalize(asset), priceDecimal: priceDec, priceDouble: priceDbl, serverTimestamp: ts, volume: vol)]
            }
        }

        if let arr = obj as? [Any] {
            // Quotex tick array: [["EURUSD_otc", 1710000000.123, 1.08452], ...]
            let ticks = parseTicksPayload(payload: arr, rawNumbers: rawNumbers, defaultWall: defaultWall)
            if !ticks.isEmpty { return ticks }

            // Payouts array
            let payouts = parsePayoutPayload(payload: arr)
            if !payouts.isEmpty { return payouts }
        }

        return []
    }

    private func parseTicksPayload(payload: Any, rawNumbers: [String], defaultWall: Date) -> [ParsedQuotexEvent] {
        var results: [ParsedQuotexEvent] = []

        // Single tick tuple: ["EURUSD_otc", 1710000000.1, 1.08452]
        if let tuple = payload as? [Any],
           tuple.count >= 3,
           let asset = tuple[0] as? String,
           let ts = parseOptionalTimestamp(tuple[1]),
           let priceDbl = doubleValue(tuple[2]),
           priceDbl > 0 {
            let priceDec = exactDecimalForDouble(priceDbl, candidates: rawNumbers)
            let vol = tuple.count >= 4 ? (doubleValue(tuple[3]) ?? 1.0) : 1.0
            results.append(.tick(symbol: SymbolNormalizer.normalize(asset), priceDecimal: priceDec, priceDouble: priceDbl, serverTimestamp: ts, volume: vol))
            return results
        }

        // Batch of tick tuples: [["EURUSD_otc", 1710000000.1, 1.08452], ...]
        if let outer = payload as? [[Any]] {
            for tuple in outer {
                if tuple.count >= 3,
                   let asset = tuple[0] as? String,
                   let ts = parseOptionalTimestamp(tuple[1]),
                   let priceDbl = doubleValue(tuple[2]),
                   priceDbl > 0 {
                    let priceDec = exactDecimalForDouble(priceDbl, candidates: rawNumbers)
                    let vol = tuple.count >= 4 ? (doubleValue(tuple[3]) ?? 1.0) : 1.0
                    results.append(.tick(symbol: SymbolNormalizer.normalize(asset), priceDecimal: priceDec, priceDouble: priceDbl, serverTimestamp: ts, volume: vol))
                }
            }
        }
        return results
    }

    private func parseHistoryPayload(payload: Any, rawText: String) -> [ParsedQuotexEvent] {
        guard let dict = payload as? [String: Any] else { return [] }
        guard let asset = (dict["asset"] ?? dict["symbol"] ?? dict["pair"]) as? String, !asset.isEmpty else {
            return []
        }
        let symbol = SymbolNormalizer.normalize(asset)
        let period = intValue(dict["period"] ?? dict["timeframe"]) ?? 60
        let rawNumbers = DecimalTokenExtractor.extractNumericStrings(from: rawText)
        var bars: [RawBar] = []

        // Format A: "candles": [[time, open, close, high, low, volume?], ...] or dicts
        if let candles = (dict["candles"] ?? dict["data"]) as? [Any] {
            for item in candles {
                if let row = item as? [Any], row.count >= 5,
                   let t = parseOptionalTimestamp(row[0]),
                   let o = doubleValue(row[1]),
                   let v2 = doubleValue(row[2]),
                   let v3 = doubleValue(row[3]),
                   let v4 = doubleValue(row[4]) {
                    // Support both [t, o, h, l, c] and Quotex [t, o, c, h, l] safely by validating high/low envelope
                    let high: Double
                    let low: Double
                    let close: Double
                    if v2 >= max(o, v3, v4) && v3 <= min(o, v2, v4) {
                        // Standard [t, o, h, l, c]
                        high = v2; low = v3; close = v4
                    } else {
                        // Quotex [t, o, c, h, l]
                        close = v2; high = max(v3, o, v2, v4); low = min(v4, o, v2, v3)
                    }
                    let vol = row.count >= 6 ? (doubleValue(row[5]) ?? 1.0) : 1.0
                    let openDec = exactDecimalForDouble(o, candidates: rawNumbers)
                    let closeDec = exactDecimalForDouble(close, candidates: rawNumbers)
                    bars.append(RawBar(
                        openTime: t,
                        closeTime: t + Double(max(1, period)),
                        open: o,
                        high: max(high, o, close),
                        low: min(low, o, close),
                        close: close,
                        openDecimal: openDec,
                        closeDecimal: closeDec,
                        volume: vol
                    ))
                } else if let cDict = item as? [String: Any],
                          let t = parseOptionalTimestamp(cDict["time"] ?? cDict["timestamp"] ?? cDict["openTime"]),
                          let o = doubleValue(cDict["open"]),
                          let h = doubleValue(cDict["high"]),
                          let l = doubleValue(cDict["low"]),
                          let c = doubleValue(cDict["close"]) {
                    let vol = doubleValue(cDict["volume"]) ?? 1.0
                    let openDec = exactDecimalForDouble(o, candidates: rawNumbers)
                    let closeDec = exactDecimalForDouble(c, candidates: rawNumbers)
                    bars.append(RawBar(
                        openTime: t,
                        closeTime: t + Double(max(1, period)),
                        open: o,
                        high: max(h, o, c),
                        low: min(l, o, c),
                        close: c,
                        openDecimal: openDec,
                        closeDecimal: closeDec,
                        volume: vol
                    ))
                }
            }
        }

        // Format B: "history": [[ts, price], ...] raw historical ticks -> bucket into 1-second or period bars
        if bars.isEmpty, let historyPoints = dict["history"] as? [[Any]] {
            for pt in historyPoints {
                if pt.count >= 2,
                   let t = parseOptionalTimestamp(pt[0]),
                   let p = doubleValue(pt[1]),
                   p > 0 {
                    let dec = exactDecimalForDouble(p, candidates: rawNumbers)
                    bars.append(RawBar(
                        openTime: t,
                        closeTime: t + 1.0,
                        open: p,
                        high: p,
                        low: p,
                        close: p,
                        openDecimal: dec,
                        closeDecimal: dec,
                        volume: 1.0
                    ))
                }
            }
            if !bars.isEmpty {
                return [.historyBackfill(symbol: symbol, periodSeconds: 1, bars: bars)]
            }
        }

        guard !bars.isEmpty else { return [] }
        return [.historyBackfill(symbol: symbol, periodSeconds: period, bars: bars)]
    }

    private func parsePayoutPayload(payload: Any) -> [ParsedQuotexEvent] {
        var events: [ParsedQuotexEvent] = []

        func decodeDict(_ dict: [String: Any]) {
            guard let asset = (dict["asset"] ?? dict["symbol"] ?? dict["pair"]) as? String, !asset.isEmpty else { return }
            let symbol = SymbolNormalizer.normalize(asset)
            let isOpen = (dict["is_open"] as? Bool) ?? (dict["isOpen"] as? Bool) ?? ((intValue(dict["is_open"]) ?? 1) != 0)
            let rawRate = doubleValue(dict["payment"] ?? dict["payout"] ?? dict["profit"] ?? dict["profitPercent"])
            let expiry = intValue(dict["expiry"] ?? dict["duration"] ?? dict["time"]) ?? 0
            if let rawRate {
                let normalized = rawRate > 1.0 ? (rawRate / 100.0) : rawRate
                events.append(.payoutUpdate(symbol: symbol, expirySeconds: expiry, rate: max(0.0, min(1.0, normalized)), isOpen: isOpen))
            } else if !isOpen {
                events.append(.payoutUpdate(symbol: symbol, expirySeconds: expiry, rate: 0.0, isOpen: false))
            }
        }

        if let dict = payload as? [String: Any] {
            decodeDict(dict)
        } else if let arr = payload as? [[String: Any]] {
            for item in arr { decodeDict(item) }
        } else if let arr = payload as? [[Any]] {
            // Quotex instruments tuple: [id, "EURUSD_otc", "EUR/USD (OTC)", "currency", ..., payoutInt, ..., isOpenBool]
            for row in arr {
                if row.count >= 6, let asset = row[1] as? String {
                    let symbol = SymbolNormalizer.normalize(asset)
                    if let payout = doubleValue(row[5]) {
                        let normalized = payout > 1.0 ? payout / 100.0 : payout
                        let isOpen: Bool
                        if row.count > 14, let openFlag = row[14] as? Bool {
                            isOpen = openFlag
                        } else {
                            isOpen = normalized > 0
                        }
                        events.append(.payoutUpdate(symbol: symbol, expirySeconds: 0, rate: max(0.0, min(1.0, normalized)), isOpen: isOpen))
                    }
                }
            }
        }
        return events
    }

    private func parseClosedOrders(payload: Any, rawText: String) -> [ParsedQuotexEvent] {
        var events: [ParsedQuotexEvent] = []

        func decodeOrder(_ dict: [String: Any]) {
            guard let asset = (dict["asset"] ?? dict["symbol"] ?? dict["pair"]) as? String, !asset.isEmpty else { return }
            let orderId = (dict["id"] as? String) ?? (dict["id"].map { "\($0)" }) ?? UUID().uuidString
            let openPriceVal = dict["openPrice"] ?? dict["open_price"]
            let closePriceVal = dict["closePrice"] ?? dict["close_price"]
            guard let openPriceVal, let closePriceVal else { return }

            let openDec = decimalFromJSON(value: openPriceVal, keyHints: ["openPrice", "open_price"], rawText: rawText)
            let closeDec = decimalFromJSON(value: closePriceVal, keyHints: ["closePrice", "close_price"], rawText: rawText)
            let profitDec = dict["profit"].map { decimalFromJSON(value: $0, keyHints: ["profit"], rawText: rawText) } ?? Decimal(0)

            let dirStr = ((dict["command"] ?? dict["direction"] ?? dict["action"]) as? String)?.lowercased()
            let dir: TradeDirection?
            if dirStr == "call" || dirStr == "up" || dirStr == "buy" {
                dir = .call
            } else if dirStr == "put" || dirStr == "down" || dirStr == "sell" {
                dir = .put
            } else {
                dir = nil
            }

            let openTs = parseTimestamp(dict["openTimestamp"] ?? dict["openTime"] ?? dict["open_time"], fallback: 0)
            let closeTs = parseTimestamp(dict["closeTimestamp"] ?? dict["closeTime"] ?? dict["close_time"], fallback: Date().timeIntervalSince1970)

            events.append(.orderClosed(
                orderId: orderId,
                symbol: SymbolNormalizer.normalize(asset),
                openPriceDecimal: openDec,
                closePriceDecimal: closeDec,
                profitDecimal: profitDec,
                direction: dir,
                openTime: openTs,
                closeTime: closeTs
            ))
        }

        if let dict = payload as? [String: Any] {
            if let deals = dict["deals"] as? [[String: Any]] {
                for deal in deals { decodeOrder(deal) }
            } else {
                decodeOrder(dict)
            }
        } else if let list = payload as? [[String: Any]] {
            for item in list { decodeOrder(item) }
        }
        return events
    }

    // MARK: - Helpers

    private func extractBinaryData(from frame: BridgeFramePayload) -> Data? {
        if let b64 = frame.base64Payload, let decoded = Data(base64Encoded: b64) {
            return decoded
        }
        if let text = frame.text {
            return text.data(using: .utf8)
        }
        return nil
    }

    private func extractSocketIOEvent(from raw: String) -> (String, String)? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("42") else { return nil }
        let jsonBody = stripNamespaceAndAck(String(trimmed.dropFirst(2)))
        guard let eventName = extractFirstArrayString(from: jsonBody) else { return nil }
        return (eventName, jsonBody)
    }

    private func stripNamespaceAndAck(_ input: String) -> String {
        var s = input
        // Optional namespace: "/nsp,"
        if s.hasPrefix("/") {
            if let comma = s.firstIndex(of: ",") {
                s = String(s[s.index(after: comma)...])
            }
        }
        // Optional numeric ack ID before '[' or '{'
        while let first = s.first, first.isNumber {
            s.removeFirst()
        }
        return s
    }

    private func extractFirstArrayString(from json: String) -> String? {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let first = arr.first as? String else {
            return nil
        }
        return first
    }

    private mutating func expireStalePending(nowNs: UInt64) {
        pendingBySocket = pendingBySocket.filter { _, pending in
            guard nowNs >= pending.createdAtMonotonicNs else { return true }
            return (nowNs - pending.createdAtMonotonicNs) <= Self.incompleteAttachmentTTLNs
        }
    }

    private mutating func recordStat(nowNs: UInt64, parsedQuote: Bool) {
        recentFrameStats.append(FrameStatSample(monotonicNs: nowNs, parsedQuote: parsedQuote))
        let cutoff = nowNs > Self.driftWindowNs ? (nowNs - Self.driftWindowNs) : 0
        recentFrameStats.removeAll { $0.monotonicNs < cutoff }
        totalRawFramesInWindow = recentFrameStats.count
        totalParsedQuotesInWindow = recentFrameStats.reduce(0) { $0 + ($1.parsedQuote ? 1 : 0) }
    }

    private mutating func appendUnknownSkeleton(_ skeleton: String) {
        lastUnknownSkeletons.append(skeleton)
        if lastUnknownSkeletons.count > 5 {
            lastUnknownSkeletons.removeFirst(lastUnknownSkeletons.count - 5)
        }
    }

    private func doubleValue(_ any: Any?) -> Double? {
        if let d = any as? Double { return d }
        if let i = any as? Int { return Double(i) }
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s) }
        return nil
    }

    private func intValue(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        if let n = any as? NSNumber { return n.intValue }
        if let s = any as? String { return Int(s) }
        return nil
    }

    private func parseOptionalTimestamp(_ any: Any?) -> TimeInterval? {
        guard let raw = doubleValue(any), raw > 1_000_000_000 else { return nil }
        // Normalize milliseconds to seconds
        return raw > 10_000_000_000 ? raw / 1000.0 : raw
    }

    private func parseTimestamp(_ any: Any?, fallback: TimeInterval) -> TimeInterval {
        parseOptionalTimestamp(any) ?? fallback
    }

    private func decimalFromJSON(value: Any, keyHints: [String], rawText: String) -> Decimal {
        let posix = Locale(identifier: "en_US_POSIX")
        if let str = value as? String, let dec = Decimal(string: str, locale: posix) {
            return dec
        }
        // Extract exact raw numeric token associated with key hint from raw JSON text
        for key in keyHints {
            if let token = DecimalTokenExtractor.extractNumber(forKey: key, in: rawText),
               let dec = Decimal(string: token, locale: posix) {
                return dec
            }
        }
        if let num = value as? NSNumber {
            let decStr = num.stringValue
            if let dec = Decimal(string: decStr, locale: posix) {
                return dec
            }
        }
        if let d = doubleValue(value) {
            return Decimal(string: String(format: "%.8f", locale: posix, d), locale: posix) ?? Decimal(d)
        }
        return Decimal(0)
    }

    private func exactDecimalForDouble(_ value: Double, candidates: [String]) -> Decimal {
        let posix = Locale(identifier: "en_US_POSIX")
        for tok in candidates {
            if let d = Double(tok), abs(d - value) <= max(1e-12, abs(value) * 1e-12),
               let dec = Decimal(string: tok, locale: posix) {
                return dec
            }
        }
        return Decimal(string: String(format: "%.8f", locale: posix, value), locale: posix) ?? Decimal(value)
    }
}

/// Extracts exact JSON decimal number tokens directly from UTF-8 text without Double intermediate rounding.
enum DecimalTokenExtractor {
    private nonisolated(unsafe) static let numberRegex: Regex<Substring> = {
        try! Regex(#"-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?"#)
    }()

    static func extractNumericStrings(from json: String) -> [String] {
        json.matches(of: numberRegex).map { String(json[$0.range]) }
    }

    static func extractNumber(forKey key: String, in json: String) -> String? {
        let escapedKey = NSRegularExpression.escapedPattern(for: key)
        guard let regex = try? Regex<Substring>("\"\(escapedKey)\"\\s*:\\s*\"?(?:-?[0-9]+(?:\\.[0-9]+)?)\"?") else {
            return nil
        }
        guard let match = json.firstMatch(of: regex) else { return nil }
        let matched = String(json[match.range])
        guard let colon = matched.firstIndex(of: ":") else { return nil }
        let rhs = matched[matched.index(after: colon)...]
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"")))
        return rhs.isEmpty ? nil : rhs
    }
}
